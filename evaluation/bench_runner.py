#!/usr/bin/env python3
"""Unified benchmark runner invoked by Infinity's web backend.

Reads <run_dir>/run.json, executes the requested suite, streams human-readable
logs to output.log, and atomically updates run.json after each task so results
are persisted to disk and survive restarts.
"""
import difflib
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import time

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent
if str(HERE) not in sys.path:
    sys.path.insert(0, str(HERE))

SWE_DATASET = "princeton-nlp/SWE-bench_Verified"
SWE_SNAPSHOT = "c104f840cc67f8b6eec6f759ebc8b2693d585d4a"
POLYGLOT_SNAPSHOT = "7e0611e77b54e2dea774cdc0aa00cf9f7ed6144f"
LOG_TAIL_LIMIT = 65536

AGENT_TIMEOUT_S = 600
TOTAL_RUN_TIMEOUT_S = 3600
BUDGET_STOP_ERRORS = ("Issue token budget exhausted", "Observed USD budget reached")

_stop_requested = False


class BenchmarkStopped(BaseException):
    """Skip subprocess.communicate's SIGINT grace period on a harness stop."""


def now_unix():
    return int(time.time())


def atomic_write_json(path: Path, data: dict):
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_suffix(".json.tmp")
    tmp.write_text(json.dumps(data, indent=2) + "\n", encoding="utf-8")
    tmp.replace(path)


def trim_tail(text: str, limit: int = LOG_TAIL_LIMIT) -> str:
    if len(text) <= limit:
        return text
    return "…(truncated)\n" + text[-limit:]


class RunState:
    def __init__(self, run_dir: Path):
        self.run_dir = run_dir.resolve()
        self.run_file = self.run_dir / "run.json"
        self.log_file = self.run_dir / "output.log"
        self.work_dir = self.run_dir / "work"
        self.work_dir.mkdir(parents=True, exist_ok=True)
        self.data = json.loads(self.run_file.read_text(encoding="utf-8"))
        self.started_mono = time.monotonic()
        self._log_buf = self.data.get("log") or ""
        self.data.setdefault("items", [])
        self.data.setdefault("options", {})

    def save(self):
        self.data["log"] = trim_tail(self._log_buf)
        atomic_write_json(self.run_file, self.data)

    def log(self, message: str):
        line = message if message.endswith("\n") else message + "\n"
        with self.log_file.open("a", encoding="utf-8") as fh:
            fh.write(line)
        self._log_buf = trim_tail(self._log_buf + line)
        print(line, end="", flush=True)

    def set_progress(self, completed: int, total: int, current: str):
        self.data["progress"] = {
            "completed": completed,
            "total": total,
            "current": current,
        }
        self.save()

    def elapsed_ms(self) -> int:
        return int(round((time.monotonic() - self.started_mono) * 1000))

    def finish(self, status: str, summary=None, error=None):
        self.data["status"] = status
        self.data["finished_at"] = now_unix()
        self.data["duration_ms"] = self.elapsed_ms()
        if summary is not None:
            self.data["summary"] = summary
        if error is not None:
            self.data["error"] = error
        self.save()


def run_child(args, *, cwd=None, env=None, timeout=None, capture=True):
    if _stop_requested:
        raise KeyboardInterrupt("Stopped")
    proc = subprocess.Popen(
        args,
        cwd=cwd,
        env=env,
        stdout=subprocess.PIPE if capture else subprocess.DEVNULL,
        stderr=subprocess.STDOUT if capture else subprocess.PIPE,
        text=True,
        start_new_session=True,
    )
    try:
        stdout, stderr = proc.communicate(timeout=timeout)
        return proc.returncode, (stdout or ""), (stderr or "")
    except BaseException as exc:
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        # An outliving process may still hold a pipe; don't drain it after a deadline.
        proc.wait(timeout=2)
        for pipe in (proc.stdout, proc.stderr):
            if pipe is not None:
                pipe.close()
        if isinstance(exc, subprocess.TimeoutExpired):
            raise TimeoutError(f"Command timed out after {timeout}s: {args[0]}") from exc
        raise


def check_cmd(*args, cwd=None, env=None):
    code, out, _ = run_child(list(args), cwd=cwd, env=env)
    if code != 0:
        tail = "\n".join(out.splitlines()[-20:])
        raise RuntimeError(f"Command failed ({args[0]}, exit {code}): {tail}")
    return out


def summarize_events(events: list):
    model_events = [
        e for e in events
        if e.get("kind") in ("model", "decision")
        and e.get("error") not in BUDGET_STOP_ERRORS
    ]
    tool_events = [e for e in events if e.get("kind") == "tool"]
    subagent_events = [
        e for e in events
        if e.get("kind") == "model"
        and e.get("error") not in BUDGET_STOP_ERRORS
        and str(e.get("worker") or "").startswith("infinity-subagent-")
    ]
    tokens_vals = []
    cost_vals = []
    for e in model_events:
        usage = e.get("usage")
        if isinstance(usage, dict):
            t = usage.get("total_tokens")
            if isinstance(t, (int, float)) and not isinstance(t, bool):
                tokens_vals.append(int(t))
            c = usage.get("cost")
            if isinstance(c, (int, float)) and not isinstance(c, bool):
                cost_vals.append(float(c))
    return {
        "model_calls": len(model_events),
        "tool_calls": len(tool_events),
        "tool_errors": sum(1 for e in tool_events if e.get("status") == "error"),
        "subagent_calls": len(subagent_events),
        "tokens": sum(tokens_vals) if tokens_vals else None,
        "usd": round(sum(cost_vals), 6) if cost_vals else None,
    }


def build_agent_config(agents: dict, token_budget: int = 0, max_usd: float = 0.0) -> dict:
    orch = (agents or {}).get("orchestrator") or {}
    sub = (agents or {}).get("subagents") or orch
    cfg = {
        "provider": orch.get("provider"),
        "model": orch.get("model"),
        "reasoning": orch.get("reasoning"),
        "routing": orch.get("routing"),
        "subagent_provider": sub.get("provider") or orch.get("provider"),
        "subagent_model": sub.get("model") or orch.get("model"),
        "subagent_reasoning": sub.get("reasoning") if "reasoning" in sub else orch.get("reasoning"),
        "subagent_routing": sub.get("routing") if "routing" in sub else orch.get("routing"),
        "token_budget": int(token_budget) if token_budget and int(token_budget) > 0 else 0,
    }
    if max_usd and float(max_usd) > 0:
        cfg["max_usd"] = float(max_usd)
    return cfg


def classify_failure_status(error) -> str:
    text = str(error or "")
    if "timed out" in text.lower():
        return "timeout"
    if any(marker in text for marker in BUDGET_STOP_ERRORS) or "budget" in text.lower():
        return "budget_reached"
    return "error"


def resolve_total_deadline(options: dict, started_mono: float) -> float:
    raw = (options or {}).get("max_total_seconds")
    limit = float(raw) if raw is not None and float(raw) > 0 else float(TOTAL_RUN_TIMEOUT_S)
    return started_mono + limit


def run_agent_turn(work: Path, prompt: str, agents: dict, token_budget: int = 0,
                   timeout: float = AGENT_TIMEOUT_S, max_usd: float = 0.0):
    hidden = work / ".infinity"
    hidden.mkdir(parents=True, exist_ok=True)
    (hidden / "prompt").write_text(prompt, encoding="utf-8")
    (hidden / "agent-config.json").write_text(
        json.dumps(build_agent_config(agents, token_budget, max_usd=max_usd), indent=2),
        encoding="utf-8",
    )
    started = time.monotonic()
    code, out, _ = run_child(
        ["sbcl", "--script", str(HERE / "bench-agent.lisp")],
        cwd=work,
        env=os.environ.copy(),
        timeout=max(1, int(timeout)),
    )
    elapsed_ms = int(round((time.monotonic() - started) * 1000))
    if code != 0:
        tail = "\n".join(out.splitlines()[-25:])
        raise RuntimeError(f"Agent process exited with code {code}:\n{tail}")
    events_path = hidden / "events"
    if not events_path.exists():
        raise RuntimeError("Agent process did not produce an event trace.")
    events = [
        json.loads(line)
        for line in events_path.read_text(encoding="utf-8").splitlines()
        if line.strip()
    ]
    if not events or events[-1].get("kind") != "outcome":
        raise RuntimeError("Incomplete agent trace (missing outcome event).")
    outcome = events[-1]
    ev = outcome.get("event") or {}
    completed = ev.get("event") == "assistant.completed"
    reply = ev.get("text") or ""
    error = ev.get("error") if not completed else None
    metrics = summarize_events(events)
    return {
        "events": events,
        "outcome": outcome,
        "completed": completed,
        "reply": reply,
        "error": error,
        "duration_ms": int(round(outcome.get("ms", elapsed_ms))),
        **metrics,
    }


def aggregate_metrics(items: list):
    toks = [it["tokens"] for it in items if isinstance(it.get("tokens"), (int, float))]
    costs = [it["usd"] for it in items if isinstance(it.get("usd"), (int, float))]
    return {
        "tokens": sum(toks) if toks else None,
        "usd": round(sum(costs), 6) if costs else None,
        "model_calls": sum(it.get("model_calls") or 0 for it in items),
        "tool_calls": sum(it.get("tool_calls") or 0 for it in items),
        "subagent_calls": sum(it.get("subagent_calls") or 0 for it in items),
    }


def grade_workspace(work, before, expected, completed):
    verified = {"completed": completed}
    actual = {}
    for name in sorted(before.keys() | expected.keys()):
        path = work / name
        if any(p.is_symlink() for p in (path, *path.parents) if p.is_relative_to(work)):
            verified[name] = False
        elif path.is_file():
            data = path.read_bytes()
            actual[name] = data.decode("utf-8", errors="replace")
            verified[name] = name in expected and data == expected[name].encode()
        else:
            verified[name] = name not in expected and not path.exists()
    for directory, dirs, files in os.walk(work):
        base = Path(directory)
        if base == work and ".infinity" in dirs:
            dirs.remove(".infinity")
        for entry in (*files, *(d for d in dirs if (base / d).is_symlink())):
            name = (base / entry).relative_to(work).as_posix()
            if name not in expected:
                verified[name] = False
    return verified, actual


def run_workspace_suite(state: RunState):
    suite = state.data["suite"]
    if suite == "filesystem":
        from filesystem_cases import CASES as tasks
    elif suite == "office":
        from office_cases import CASES as tasks
    elif suite == "os-inventory":
        from os_cases import CASES as tasks
    else:
        from tasks import TASKS as tasks, checks

    options = state.data.get("options") or {}
    trials = max(1, min(5, int(options.get("trials") or 1)))
    max_usd = float(options.get("max_usd") or 0)
    total_deadline = resolve_total_deadline(options, state.started_mono)
    agents = state.data.get("agents") or {}
    task_names = list(tasks)
    total = len(task_names) * trials
    completed = 0
    state.log(f"{suite}: {len(task_names)} tasks x {trials} trial(s) (total limit {int(total_deadline - state.started_mono)}s)")
    state.set_progress(0, total, f"Starting {suite}…")

    for trial in range(1, trials + 1):
        for task in task_names:
            if _stop_requested:
                raise KeyboardInterrupt("Stopped")
            label = f"{task} (trial {trial}/{trials})" if trials > 1 else task
            remaining = total_deadline - time.monotonic()
            if remaining <= 0:
                item = {
                    "id": f"{task}-t{trial}" if trials > 1 else task,
                    "name": task,
                    "trial": trial,
                    "status": "skipped",
                    "passed": False,
                    "error": "Total run time limit reached",
                    "duration_ms": 0,
                }
                state.data["items"].append(item)
                completed += 1
                state.log(f"[{completed}/{total}] {label} -> SKIPPED (total time limit reached)")
                state.set_progress(completed, total, f"Skipped {label}")
                continue
            phase_timeout = min(AGENT_TIMEOUT_S, max(1, int(remaining)))
            state.set_progress(completed, total, f"Running {label} (rem {int(remaining)}s)…")
            state.log(f"[{completed + 1}/{total}] {label} (timeout {phase_timeout}s, rem {int(remaining)}s) …")
            prompt, before, expected = tasks[task][:3]
            if suite != "synthetic":
                prompt = ("Prefer native Common Lisp operations; you may write your own tools. "
                          "Keep extra helper files under .infinity/; leave only the requested outputs. "
                          "Use Bash only if no other option exists.\n\n" + prompt)
            try:
                with tempfile.TemporaryDirectory(prefix="infinity-bench-syn-") as tmp:
                    work = Path(tmp)
                    for rel_path, contents in before.items():
                        target = work / rel_path
                        target.parent.mkdir(parents=True, exist_ok=True)
                        target.write_bytes(contents.encode("utf-8"))
                    turn = run_agent_turn(work, prompt, agents, token_budget=0,
                                          timeout=phase_timeout, max_usd=max_usd)
                    if suite == "synthetic":
                        actual = {
                            str(p.relative_to(work)): p.read_bytes().decode("utf-8", errors="replace")
                            for p in work.rglob("*")
                            if p.is_file() and not any(part.startswith(".") for part in p.relative_to(work).parts)
                        }
                        verified, unintended = checks(
                            task, actual, turn["reply"], turn["events"], turn["completed"]
                        )
                    else:
                        verified, actual = grade_workspace(work, before, expected, turn["completed"])
                        unintended = [p for p in before if before[p] == expected.get(p) and not verified[p]]
                    diff = {
                        p: "".join(
                            difflib.unified_diff(
                                before.get(p, "").splitlines(True),
                                actual.get(p, "").splitlines(True),
                                "before",
                                "after",
                            )
                        )
                        for p in sorted(actual.keys() | before.keys())
                        if actual.get(p) != before.get(p)
                    }
                    passed = all(verified.values())
                    status = "passed" if passed else (
                        classify_failure_status(turn["error"]) if turn["error"] else "failed"
                    )
                    item = {
                        "id": f"{task}-t{trial}" if trials > 1 else task,
                        "name": task,
                        "trial": trial,
                        "status": status,
                        "passed": passed,
                        "checks": verified,
                        "unintended": unintended,
                        "diff": diff,
                        "reply": turn["reply"],
                        "error": turn["error"],
                        "duration_ms": turn["duration_ms"],
                        "tokens": turn["tokens"],
                        "usd": turn["usd"],
                        "model_calls": turn["model_calls"],
                        "tool_calls": turn["tool_calls"],
                        "subagent_calls": turn["subagent_calls"],
                    }
            except KeyboardInterrupt:
                raise
            except Exception as exc:
                item = {
                    "id": f"{task}-t{trial}" if trials > 1 else task,
                    "name": task,
                    "trial": trial,
                    "status": classify_failure_status(exc),
                    "passed": False,
                    "error": str(exc),
                    "duration_ms": 0,
                }
            state.data["items"].append(item)
            completed += 1
            verdict = "PASS" if item["passed"] else item["status"].upper()
            state.log(f"  -> {verdict} ({item.get('duration_ms', 0) / 1000:.1f}s)")
            state.set_progress(completed, total, f"Finished {label}")

    items = state.data["items"]
    passed_count = sum(1 for it in items if it.get("passed"))
    rate = passed_count / total if total else 0.0
    agg = aggregate_metrics(items)
    summary = {
        "passed": passed_count,
        "total": total,
        "pass_rate": round(rate, 4),
        "headline": f"{passed_count}/{total} passed ({rate:.0%})",
        "unintended_runs": sum(1 for it in items if it.get("unintended")),
        **agg,
    }
    state.log(f"Done: {summary['headline']}")
    state.finish("completed", summary=summary)


def snapshot_git(source, revision, target):
    check_cmd("git", "clone", "--quiet", "--no-checkout", "--no-hardlinks", str(source), str(target))
    check_cmd("git", "checkout", "--quiet", "--detach", str(revision), cwd=target)


def run_swe_bench(state: RunState):
    options = state.data.get("options") or {}
    limit = max(1, min(20, int(options.get("limit") or 5)))
    token_budget = max(0, int(options.get("token_budget") if options.get("token_budget") is not None else 100000))
    max_usd = float(options.get("max_usd") or 0)
    total_deadline = resolve_total_deadline(options, state.started_mono)
    agents = state.data.get("agents") or {}

    state.set_progress(0, limit, "Checking Docker and SWE-bench dependencies…")
    state.log("Checking Docker daemon and SWE-bench Python environment…")
    code, docker_out, _ = run_child(["docker", "info"])
    if code != 0:
        raise RuntimeError(
            "Docker daemon is not accessible. Start Docker or run ./workbench/swe-bench-verified.sh --setup-only.\n"
            + "\n".join(docker_out.splitlines()[-8:])
        )
    os.environ.setdefault("HF_HUB_DISABLE_PROGRESS_BARS", "1")
    try:
        from datasets import load_dataset
        from datasets.utils import logging as datasets_logging
        import swebench.harness.run_evaluation  # noqa: F401
    except ImportError as exc:
        raise RuntimeError(
            f"SWE-bench Python dependencies are missing ({exc}). "
            "Run ./workbench/swe-bench-verified.sh --setup-only to install swebench==3.0.15 and datasets."
        ) from exc

    datasets_logging.set_verbosity_error()
    datasets_logging.disable_progress_bar()

    state.set_progress(0, limit, "Loading SWE-bench Verified dataset…")
    state.log(f"Loading {SWE_DATASET} (snapshot {SWE_SNAPSHOT[:10]}, first {limit} deterministic issues)…")
    rows = sorted(
        load_dataset(SWE_DATASET, revision=SWE_SNAPSHOT, split="test"),
        key=lambda row: hashlib.sha256(row["instance_id"].encode()).digest(),
    )[:limit]

    repo_cache = ROOT / ".evaluations/swe-bench/repo-cache"
    repo_cache.mkdir(parents=True, exist_ok=True)
    predictions = []

    for idx, row in enumerate(rows, 1):
        if _stop_requested:
            raise KeyboardInterrupt("Stopped")
        issue_id = row["instance_id"]
        remaining = total_deadline - time.monotonic()
        if remaining <= 0:
            item = {
                "id": issue_id,
                "name": issue_id,
                "repo": row["repo"],
                "status": "skipped",
                "passed": False,
                "has_patch": False,
                "error": "Total run time limit reached",
                "duration_ms": 0,
            }
            predictions.append({
                "instance_id": issue_id,
                "model_patch": "",
                "model_name_or_path": state.data["id"],
            })
            state.data["items"].append(item)
            state.log(f"[{idx}/{limit}] {issue_id} -> SKIPPED (total time limit reached)")
            state.set_progress(idx, limit, f"Skipped {idx}/{limit}: {issue_id}")
            continue
        phase_timeout = min(AGENT_TIMEOUT_S, max(1, int(remaining)))
        state.set_progress(idx - 1, limit, f"Running {issue_id} ({idx}/{limit}, rem {int(remaining)}s)…")
        state.log(f"[{idx}/{limit}] {issue_id} (timeout {phase_timeout}s, rem {int(remaining)}s) …")

        bare_repo = repo_cache / row["repo"].replace("/", "__")
        if not bare_repo.exists():
            state.log(f"  Cloning {row['repo']} into cache…")
            tmp_bare = repo_cache / (row["repo"].replace("/", "__") + f".tmp-{os.getpid()}")
            if tmp_bare.exists():
                shutil.rmtree(tmp_bare, ignore_errors=True)
            check_cmd("git", "clone", "--bare", "--quiet", f"https://github.com/{row['repo']}.git", str(tmp_bare))
            tmp_bare.replace(bare_repo)

        try:
            with tempfile.TemporaryDirectory(prefix="infinity-bench-swe-") as tmp:
                work = Path(tmp) / "issue"
                snapshot_git(bare_repo, row["base_commit"], work)
                shutil.rmtree(work / ".git")
                check_cmd("git", "init", "-q", cwd=work)
                check_cmd("git", "add", "-f", ".", cwd=work)
                check_cmd(
                    "git", "-c", "user.name=benchmark", "-c", "user.email=bench@localhost",
                    "commit", "-qm", "base", cwd=work,
                )
                base_sha = check_cmd("git", "rev-parse", "HEAD", cwd=work).strip()
                turn = run_agent_turn(work, row["problem_statement"], agents, token_budget=token_budget,
                                      timeout=phase_timeout, max_usd=max_usd)
                check_cmd("git", "add", "-A", "--", ".", ":(exclude).infinity", cwd=work)
                patch = check_cmd(
                    "git", "diff", "--cached", "--binary", base_sha, "--", ".", ":(exclude).infinity", cwd=work
                )
                has_patch = bool(patch.strip())
                trace_path = state.work_dir / f"{issue_id}.json"
                atomic_write_json(
                    trace_path,
                    {"instance_id": issue_id, "patch": patch, "events": turn["events"]},
                )
                item = {
                    "id": issue_id,
                    "name": issue_id,
                    "repo": row["repo"],
                    "status": "patched" if has_patch else "empty_patch",
                    "passed": False,
                    "has_patch": has_patch,
                    "patch": patch[:32768],
                    "reply": turn["reply"][:8192],
                    "error": turn["error"],
                    "duration_ms": turn["duration_ms"],
                    "tokens": turn["tokens"],
                    "usd": turn["usd"],
                    "model_calls": turn["model_calls"],
                    "tool_calls": turn["tool_calls"],
                    "subagent_calls": turn["subagent_calls"],
                }
                predictions.append({
                    "instance_id": issue_id,
                    "model_patch": patch,
                    "model_name_or_path": state.data["id"],
                })
                state.log(
                    f"  -> {'patch' if has_patch else 'empty patch'} ({turn['duration_ms'] / 1000:.1f}s)"
                )
        except KeyboardInterrupt:
            raise
        except Exception as exc:
            item = {
                "id": issue_id,
                "name": issue_id,
                "repo": row["repo"],
                "status": classify_failure_status(exc),
                "passed": False,
                "has_patch": False,
                "error": str(exc),
                "duration_ms": 0,
            }
            predictions.append({
                "instance_id": issue_id,
                "model_patch": "",
                "model_name_or_path": state.data["id"],
            })
            state.log(f"  -> ERROR: {exc}")

        state.data["items"].append(item)
        state.set_progress(idx, limit, f"Generated patch {idx}/{limit}: {issue_id}")

    pred_path = state.work_dir / "predictions.json"
    atomic_write_json(pred_path, predictions)
    ids = [row["instance_id"] for row in rows]
    run_id_tag = re.sub(r"[^a-zA-Z0-9_-]", "_", state.data["id"])[:48]
    state.set_progress(limit, limit, "Grading patches with official SWE-bench Docker harness…")
    state.log("Running official SWE-bench Docker grader…")

    code, grader_out, _ = run_child(
        [
            sys.executable, "-m", "swebench.harness.run_evaluation",
            "--dataset_name", SWE_DATASET,
            "--predictions_path", str(pred_path),
            "--run_id", run_id_tag,
            "--instance_ids", *ids,
        ],
        cwd=state.work_dir,
    )
    (state.work_dir / "grader.log").write_text(grader_out, encoding="utf-8")
    if code != 0:
        tail = "\n".join(grader_out.splitlines()[-30:])
        state.log(tail)
        raise RuntimeError(f"SWE-bench grader failed (exit {code}). See grader.log for details.")

    grade_candidates = [
        state.work_dir / "logs" / "run_evaluation" / run_id_tag / "results.json",
        state.work_dir / f"{state.data['id']}.{run_id_tag}.json",
    ]
    grade_path = next((p for p in grade_candidates if p.exists()), None)
    if not grade_path:
        found = list(state.work_dir.glob(f"*{run_id_tag}*.json"))
        grade_path = found[0] if found else None
    if not grade_path or not grade_path.exists():
        raise RuntimeError("Official SWE-bench grader did not produce a results JSON file.")

    grades = json.loads(grade_path.read_text(encoding="utf-8"))
    resolved_set = set(grades.get("resolved_ids") or [])
    unresolved_set = set(grades.get("unresolved_ids") or [])
    empty_set = set(grades.get("empty_patch_ids") or [])
    error_set = set(grades.get("error_ids") or []) | set(grades.get("infra_failure_ids") or [])

    for item in state.data["items"]:
        iid = item["id"]
        if iid in resolved_set:
            item["status"] = "resolved"
            item["passed"] = True
        elif iid in unresolved_set:
            item["status"] = "unresolved"
            item["passed"] = False
        elif iid in empty_set:
            item["status"] = "empty_patch"
            item["passed"] = False
        elif iid in error_set:
            item["status"] = "error"
            item["passed"] = False

    resolved_count = len(resolved_set)
    rate = resolved_count / limit if limit else 0.0
    agg = aggregate_metrics(state.data["items"])
    usd = agg["usd"]
    summary = {
        "passed": resolved_count,
        "resolved": resolved_count,
        "total": limit,
        "pass_rate": round(rate, 4),
        "resolution_rate": round(rate, 4),
        "headline": f"{resolved_count}/{limit} resolved ({rate:.0%})",
        "patched": sum(1 for it in state.data["items"] if it.get("has_patch")),
        "empty_patches": len(empty_set),
        "usd_per_solved": round(usd / resolved_count, 6) if (usd is not None and resolved_count) else None,
        **agg,
    }
    state.log(f"Done: {summary['headline']}")
    state.finish("completed", summary=summary)


def run_polyglot(state: RunState):
    options = state.data.get("options") or {}
    repo_path = Path(str(options.get("repo_path") or "/tmp/polyglot")).expanduser().resolve()
    token_budget = max(0, int(options.get("token_budget") if options.get("token_budget") is not None else 100000))
    max_usd = float(options.get("max_usd") or 0)
    total_deadline = resolve_total_deadline(options, state.started_mono)
    agents = state.data.get("agents") or {}
    exercises = ("zipper", "wordy", "zebra-puzzle")
    total = len(exercises)

    state.set_progress(0, total, "Checking Docker and Polyglot repository…")
    if not repo_path.exists():
        raise RuntimeError(
            f"Polyglot repository not found at {repo_path}. "
            "Clone it first: git clone https://github.com/Aider-AI/polyglot-benchmark /tmp/polyglot"
        )
    code, docker_out, _ = run_child(["docker", "info"])
    if code != 0:
        raise RuntimeError(
            "Docker daemon is not accessible for Polyglot grading.\n"
            + "\n".join(docker_out.splitlines()[-8:])
        )

    with tempfile.TemporaryDirectory(prefix="infinity-bench-poly-") as tmp:
        temp = Path(tmp)
        source = temp / "exercises"
        try:
            snapshot_git(repo_path, POLYGLOT_SNAPSHOT, source)
        except Exception:
            snapshot_git(repo_path, "HEAD", source)

        for idx, name in enumerate(exercises, 1):
            if _stop_requested:
                raise KeyboardInterrupt("Stopped")
            remaining = total_deadline - time.monotonic()
            if remaining <= 0:
                item = {
                    "id": name,
                    "name": name,
                    "status": "skipped",
                    "passed": False,
                    "error": "Total run time limit reached",
                    "duration_ms": 0,
                }
                state.data["items"].append(item)
                state.log(f"[{idx}/{total}] {name} -> SKIPPED (total time limit reached)")
                state.set_progress(idx, total, f"Skipped {name}")
                continue
            phase_timeout = min(AGENT_TIMEOUT_S, max(1, int(remaining)))
            state.set_progress(idx - 1, total, f"Running {name} ({idx}/{total}, rem {int(remaining)}s)…")
            state.log(f"[{idx}/{total}] {name} (timeout {phase_timeout}s, rem {int(remaining)}s) …")
            original = source / "python/exercises/practice" / name
            work = temp / f"work-{name}"
            work.mkdir()
            solution_name = name.replace("-", "_") + ".py"
            shutil.copy(original / solution_name, work / solution_name)
            prompt = "\n".join(
                p.read_text(encoding="utf-8") for p in sorted((original / ".docs").glob("instructions*.md"))
            )
            try:
                turn = run_agent_turn(work, prompt, agents, token_budget=token_budget,
                                      timeout=phase_timeout, max_usd=max_usd)
                shutil.copy(original / (solution_name[:-3] + "_test.py"), work)
                tcode, tout, _ = run_child(
                    [
                        "docker", "run", "--rm", "--network=none", "--read-only",
                        "-v", f"{work}:/work:ro", "-w", "/work", "python:3.12-slim",
                        "python", "-B", "-m", "unittest", "discover", "-p", "*_test.py",
                    ],
                    timeout=180,
                )
                if tcode not in (0, 1):
                    raise RuntimeError(f"Docker unittest failed (exit {tcode}): {tout}")
                passed = tcode == 0
                item = {
                    "id": name,
                    "name": name,
                    "status": "passed" if passed else "failed",
                    "passed": passed,
                    "test_output": tout[:16384],
                    "solution": (work / solution_name).read_text(encoding="utf-8", errors="replace")[:16384],
                    "reply": turn["reply"][:8192],
                    "error": turn["error"],
                    "duration_ms": turn["duration_ms"],
                    "tokens": turn["tokens"],
                    "usd": turn["usd"],
                    "model_calls": turn["model_calls"],
                    "tool_calls": turn["tool_calls"],
                    "subagent_calls": turn["subagent_calls"],
                }
                state.log(f"  -> {'PASS' if passed else 'FAIL'} ({turn['duration_ms'] / 1000:.1f}s)")
            except KeyboardInterrupt:
                raise
            except Exception as exc:
                item = {
                    "id": name,
                    "name": name,
                    "status": classify_failure_status(exc),
                    "passed": False,
                    "error": str(exc),
                    "duration_ms": 0,
                }
                state.log(f"  -> ERROR: {exc}")
            state.data["items"].append(item)
            state.set_progress(idx, total, f"Finished {name}")

    items = state.data["items"]
    passed_count = sum(1 for it in items if it.get("passed"))
    rate = passed_count / total if total else 0.0
    agg = aggregate_metrics(items)
    summary = {
        "passed": passed_count,
        "total": total,
        "pass_rate": round(rate, 4),
        "headline": f"{passed_count}/{total} passed ({rate:.0%})",
        **agg,
    }
    state.log(f"Done: {summary['headline']}")
    state.finish("completed", summary=summary)


def parse_latency_table(output: str):
    items = []
    for line in output.splitlines():
        m = re.match(r"^\|\s*(.+?)\s*\|\s*([0-9]+(?:\.[0-9]+)?)\s*\|\s*([0-9]+(?:\.[0-9]+)?)\s*\|$", line)
        if m:
            label = m.group(1).strip()
            median_ms = float(m.group(2))
            p95_ms = float(m.group(3))
            items.append({
                "id": re.sub(r"[^a-z0-9]+", "-", label.lower()).strip("-"),
                "name": label,
                "status": "passed",
                "passed": True,
                "median_ms": median_ms,
                "p95_ms": p95_ms,
                "duration_ms": round(median_ms, 3),
            })
    return items


def run_local_lisp_bench(state: RunState, script_rel: str, label: str):
    state.set_progress(0, 1, f"Running {label}…")
    state.log(f"Running sbcl --script {script_rel} …")
    code, out, _ = run_child(["sbcl", "--script", str(ROOT / script_rel)], cwd=ROOT)
    state.log(out)
    if code != 0:
        raise RuntimeError(f"{label} failed with exit code {code}")
    items = parse_latency_table(out)
    state.data["items"] = items
    state.set_progress(1, 1, "Completed")
    if items:
        medians = [it["median_ms"] for it in items]
        headline = f"{len(items)} ops · median {min(medians):.2f}–{max(medians):.2f} ms"
    else:
        headline = "Completed"
    summary = {
        "passed": len(items),
        "total": len(items),
        "pass_rate": 1.0 if items else 0.0,
        "headline": headline,
        "fastest_ms": min((it["median_ms"] for it in items), default=None),
        "slowest_ms": max((it["median_ms"] for it in items), default=None),
    }
    state.finish("completed", summary=summary)


def run_editor_probe(state: RunState):
    state.set_progress(0, 2, "Running Self-Edit Probe (live + cold-boot)…")
    state.log("Running python3 evaluation/editor-probe.py …")
    code, out, _ = run_child([sys.executable, str(HERE / "editor-probe.py")], cwd=ROOT)
    state.log(out)
    parsed = {}
    for line in reversed(out.splitlines()):
        line = line.strip()
        if line.startswith("{") and line.endswith("}"):
            try:
                parsed = json.loads(line)
                break
            except json.JSONDecodeError:
                pass
    items = []
    for phase, title in (("live", "Live self-edit"), ("cold", "Cold-boot persistence")):
        ok = bool(parsed.get(phase)) if phase in parsed else (code == 0)
        items.append({
            "id": phase,
            "name": title,
            "status": "passed" if ok else "failed",
            "passed": ok,
        })
    state.data["items"] = items
    state.set_progress(2, 2, "Completed")
    passed_count = sum(1 for it in items if it["passed"])
    rate = passed_count / len(items)
    summary = {
        "passed": passed_count,
        "total": len(items),
        "pass_rate": round(rate, 4),
        "headline": f"{passed_count}/{len(items)} phases passed",
    }
    if code != 0 and passed_count == len(items):
        raise RuntimeError(f"Self-Edit Probe exited with code {code}")
    state.finish("completed" if passed_count == len(items) else "failed", summary=summary,
                 error=None if passed_count == len(items) else "One or more self-edit phases failed.")


def main():
    global _stop_requested
    if len(sys.argv) != 2:
        print("Usage: bench_runner.py <run_dir>", file=sys.stderr)
        return 2

    try:
        os.setsid()
    except OSError:
        pass

    run_dir = Path(sys.argv[1])
    state = RunState(run_dir)

    def handle_stop(signum, _frame):
        global _stop_requested
        _stop_requested = True
        raise BenchmarkStopped(f"Received signal {signum}")

    signal.signal(signal.SIGTERM, handle_stop)
    signal.signal(signal.SIGINT, handle_stop)

    suite = state.data.get("suite")
    try:
        if suite in ("synthetic", "os-inventory", "filesystem", "office"):
            run_workspace_suite(state)
        elif suite == "swe-bench":
            run_swe_bench(state)
        elif suite == "polyglot":
            run_polyglot(state)
        elif suite == "file-tools":
            run_local_lisp_bench(state, "benchmarks/file-tools.lisp", "File Tools Latency")
        elif suite == "git-tools":
            run_local_lisp_bench(state, "benchmarks/git-tools.lisp", "Git Tools Latency")
        elif suite == "editor-probe":
            run_editor_probe(state)
        else:
            raise ValueError(f"Unknown benchmark suite: {suite}")
        return 0
    except (BenchmarkStopped, KeyboardInterrupt):
        state.log("Benchmark stopped by user.")
        items = state.data.get("items") or []
        passed_count = sum(1 for it in items if it.get("passed"))
        summary = state.data.get("summary") or {
            "passed": passed_count,
            "total": len(items),
            "headline": f"Stopped ({passed_count}/{len(items)} passed)" if items else "Stopped",
            **aggregate_metrics(items),
        }
        state.finish("stopped", summary=summary)
        return 143
    except Exception as exc:
        state.log(f"Benchmark failed: {exc}")
        state.finish("failed", error=str(exc))
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
