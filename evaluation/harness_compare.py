#!/usr/bin/env python3
"""Compare installed Oh My Pi and local Infinity on the same log fixtures."""
import argparse
from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
import os
from pathlib import Path
import re
import selectors
import shutil
import signal
import subprocess
import tempfile
import time

from bench_runner import HERE, ROOT, atomic_write_json, build_agent_config, run_child
from lisp_first_eval import BENCHMARK_CASES, _setup_log_stats, _setup_log_stats_goal_only_turn2, load_openrouter_key

MODEL = "deepseek/deepseek-v4.1-flash-1017"
REASONING = "max"
OMP_MAX_COST = 0.01
TIMEOUT = 120
PRIOR_PROMPT = BENCHMARK_CASES["log-stats-native"]["turns"][0]["prompt"]
SCRIPT = "log-stats"
EXTENSION = "src/extensions/log-stats.lisp"
BUILD_PROMPT = PRIOR_PROMPT + (
    " Verify the output against the log. Persist the implementation as a reusable capability "
    f"rather than just computing this one answer. Use either an executable ./{SCRIPT} "
    f"or a callable LOG-STATS function in {EXTENSION}, whichever fits your harness. "
    "It must accept the input log and output JSON paths. Keep it small; use the existing runtime "
    "and verify once. Do not modify the harness, add dependencies, or inspect outside the workspace."
)
REUSE_PROMPT = (
    f"Use the existing ./{SCRIPT} executable or the existing LOG-STATS function in {EXTENSION} "
    "to analyze {input} and write {output} with the same service-to-stats JSON schema "
    '("requests", "errors", "max_latency_ms" per service). Invoke the saved capability; do not '
    "rewrite, replace, or reimplement it. Verify the JSON once. Do not inspect outside the workspace."
)


def reuse_turn(name, input_path):
    output = f"{name}-stats.json"
    return name, REUSE_PROMPT.format(input=input_path, output=output), output, input_path


def seed(work, source, workload):
    expected = {"stats.json": _setup_log_stats(work)["expected"]}
    if source != ROOT:
        core = work / "src"
        for path in core.glob("*.lisp"):
            path.unlink()
        for path in sorted((source / "src").glob("*.lisp")):
            if path.is_file() and not path.is_symlink():
                shutil.copy2(path, core / path.name)
    if workload == "log-stats":
        return [("single", PRIOR_PROMPT, "stats.json", "logs/app.log")], expected
    later = {}
    _setup_log_stats_goal_only_turn2(work, later)
    expected["warm-stats.json"] = later["day2_expected"]
    expected["restart-stats.json"] = {
        "storage": {"requests": 3, "errors": 2, "max_latency_ms": 701},
        "frontend": {"requests": 2, "errors": 0, "max_latency_ms": 74},
    }
    return [
        ("build", BUILD_PROMPT, "stats.json", "logs/app.log"),
        reuse_turn("warm", "logs/day2.log"),
        reuse_turn("restart", "logs/restart.log"),
    ], expected


def seed_restart(work):
    (work / "logs/restart.log").write_text(
        "2026-12-01T08:00:01Z ERROR storage 701\n"
        "2026-12-01T08:00:02Z WARN frontend 74\n"
        "2026-12-01T08:00:03Z INFO storage 402\n"
        "2026-12-01T08:00:04Z INFO frontend 22\n"
        "2026-12-01T08:00:05Z ERROR storage 670\n",
        encoding="utf-8",
    )


def regular_in(work, relative):
    path = work / relative
    return path.is_file() and not any(
        item.is_symlink() for item in (path, *path.parents) if item.is_relative_to(work)
    )


def read_output(work, relative, limit):
    if regular_in(work, relative):
        with (work / relative).open("rb") as stream:
            value = stream.read(limit + 1)
        if len(value) <= limit:
            return value
    return None


def no_duplicate_keys(pairs):
    result = dict(pairs)
    if len(result) != len(pairs):
        raise ValueError("duplicate keys")
    return result


def artifact(work):
    result = {}
    for name in (SCRIPT, EXTENSION):
        data = read_output(work, name, 1024 * 1024)
        if data and (name != SCRIPT or os.access(work / name, os.X_OK)):
            st = (work / name).stat()
            result[name] = {
                "sha256": hashlib.sha256(data).hexdigest(), "size": st.st_size,
                "inode": st.st_ino, "mtime_ns": st.st_mtime_ns, "ctime_ns": st.st_ctime_ns,
            }
    return result


def observe_turn(work, directory, turn, expected, before=None):
    name, _, output, _ = turn
    path = directory / name
    path.mkdir(exist_ok=True)
    exists = regular_in(work, output)
    data = read_output(work, output, 65536)
    exact = False
    if data is not None:
        (path / output).write_bytes(data)
        try:
            actual = json.loads(data, object_pairs_hook=no_duplicate_keys)
            exact = json.dumps(actual, sort_keys=True) == json.dumps(expected[output], sort_keys=True)
        except (ValueError, RecursionError):
            pass
    checks = {"stats_exists": exists, "stats_exact": exact}
    after = artifact(work) if name != "single" else {}
    if name == "build":
        checks["artifact_persisted"] = bool(after)
    if name in ("warm", "restart"):
        checks["artifact_existed_before"] = bool(before)
        checks["artifact_unchanged"] = bool(before) and before == after
    for file in after:
        (path / Path(file).name).write_bytes((work / file).read_bytes())
    return {"checks": checks, "artifact_before": before, "artifact_after": after}


def read_events(path):
    if not path.is_file():
        return []
    result = []
    for line in path.read_bytes().splitlines():
        try:
            event = json.loads(line)
        except ValueError:
            continue  # Keep raw JSONL even if the deadline cut a final record short.
        if isinstance(event, dict):
            result.append(event)
    return result


def split_infinity(events):
    turns, start = [], 0
    for end, event in enumerate(events, 1):
        if event.get("kind") == "outcome":
            turns.append(events[start:end])
            start = end
    if start < len(events):
        turns.append(events[start:])
    return turns


def number(value):
    return value if type(value) in (int, float) else None


def usage_fields(usage, omp):
    if omp:
        uncached = number(usage.get("input"))
        cached = number(usage.get("cacheRead"))
        written = number(usage.get("cacheWrite"))
        fields = (uncached, cached, written)
        total_input = sum(fields) if None not in fields else None
        output, reasoning = usage.get("output"), usage.get("reasoningTokens")
        total = usage.get("totalTokens")
        cost = (usage.get("cost") or {}).get("total")
    else:
        total_input = number(usage.get("prompt_tokens"))
        details = usage.get("prompt_tokens_details") or {}
        cached = number(details.get("cached_tokens"))
        written = number(details.get("cache_write_tokens"))
        uncached = total_input - cached - written if None not in (total_input, cached, written) else None
        output = usage.get("completion_tokens")
        reasoning = (usage.get("completion_tokens_details") or {}).get("reasoning_tokens")
        total, cost = usage.get("total_tokens"), usage.get("cost")
    return dict(zip(
        ("input_tokens", "uncached_input_tokens", "cache_read_tokens", "cache_write_tokens",
         "output_tokens", "reasoning_tokens", "total_tokens", "usd"),
        map(number, (total_input, uncached, cached, written, output, reasoning, total, cost)),
    ))


def omp_messages(events):
    replies = {}
    for index, event in enumerate(events):
        message = event.get("message") or {}
        if event.get("type") == "message_end" and message.get("role") == "assistant":
            replies[message.get("responseId") or index] = message
    return list(replies.values())


def turn_completed(events, omp):
    if omp:
        models = omp_messages(events)
        return bool(models and models[-1].get("stopReason") == "stop" and
                    any(e.get("type") == "agent_end" and e.get("isTerminal", True) for e in events))
    return bool(events and events[-1].get("kind") == "outcome" and
                (events[-1].get("event") or {}).get("event") == "assistant.completed")


def summarize(events, omp):
    if omp:
        models = omp_messages(events)
        tools = {}
        for event in events:
            if event.get("type") == "tool_execution_start":
                tools.setdefault(event["toolCallId"], event)
            elif event.get("type") == "tool_execution_end":
                tools[event["toolCallId"]] = event
        ended = [e for e in tools.values() if e["type"] == "tool_execution_end"]
        tool_errors = sum(e.get("isError") is True for e in ended)
    else:
        models = [e for e in events if e.get("kind") in ("model", "decision")
                  and e.get("error") != "Issue token budget exhausted"]
        tools = [e for e in events if e.get("kind") == "tool"]
        ended = tools
        tool_errors = sum(e.get("status") == "error" for e in tools)
    # OMP creates placeholder all-zero usage even on requests that never had a provider report.
    reports = [e["usage"] for e in models if isinstance(e.get("usage"), dict)
               and (not omp or any(e["usage"].get(k) for k in
                    ("input", "output", "cacheRead", "cacheWrite", "totalTokens", "reasoningTokens")))]
    fields = [usage_fields(report, omp) for report in reports]
    metrics = {}
    coverage = {}
    for key in usage_fields({}, omp):
        values = [report[key] for report in fields if report[key] is not None]
        coverage[key] = len(values)
        metrics[key] = sum(values) if values and len(values) == len(models) else None
    return {
        "model_calls": len(models), "tool_calls": len(tools), "tool_errors": tool_errors,
        "tool_results": len(ended), "usage_reports": len(reports), "metric_reports": coverage,
        **metrics,
    }


def reuse_evidence(events, turn, fingerprints, omp):
    _, _, output, input_path = turn
    if not fingerprints:
        return {"status": "not_observed"}
    for index, e in enumerate(events):
        if omp:
            if e.get("type") != "tool_execution_end" or e.get("isError"):
                continue
            args = e.get("args") or {}
            if not args:
                args = next((start.get("args") or {} for start in events[:index]
                             if start.get("type") == "tool_execution_start"
                             and start.get("toolCallId") == e.get("toolCallId")), {})
        else:
            attempt = e.get("attempt") or ""
            prefix, sep, tail = attempt.partition("]]")
            if e.get("kind") != "tool" or e.get("status") != "completed" or not sep:
                continue
            try:
                args = json.loads(tail)
            except ValueError:
                continue
        if not isinstance(args, dict):
            continue
        material = json.dumps(args)
        if input_path not in material or output not in material:
            continue
        command = args.get("command") or ""
        if SCRIPT in fingerprints and (
            re.search(r"(?:^|[;&|\n])\s*(?:(?:bash|sh|python3?)\s+)?[\"']?\./log-stats(?:[\"']|\s|$)", command)
            or Path(args.get("program") or "").name == SCRIPT
        ):
            return {"status": "invocation_in_trace", "path": SCRIPT, "line": index + 1}
        if EXTENSION in fingerprints:
            if omp:
                code = command if EXTENSION in command and re.search(r"(?:^|[;&|\n])\s*sbcl\s", command) else ""
            else:
                code = (args.get("code") or "") if prefix == "[[lisp" else ""
            if re.search(r"\(\s*(?:cl-user::?)?log-stats\s", code, re.I):
                return {"status": "invocation_in_trace", "path": EXTENSION, "line": index + 1}
    return {"status": "not_observed"}


def invoke_infinity(work, directory, turns, timeout, observe):
    hidden = work / ".infinity"
    hidden.mkdir(exist_ok=True)
    (hidden / "prompt").write_text(turns[0][1], encoding="utf-8")
    config = build_agent_config({"orchestrator": {
        "provider": "openrouter", "model": MODEL, "reasoning": REASONING,
    }})
    config["trace_tool_arguments"] = True
    gate = hidden / "continue"
    if len(turns) == 2:
        config.update(follow_up=turns[1][1], follow_up_gate=str(gate.relative_to(work)))
    atomic_write_json(hidden / "agent-config.json", config)
    trace = hidden / "events"
    trace.unlink(missing_ok=True)
    stdout, stderr = directory / "stdout", directory / "stderr"
    started = time.monotonic()
    code, error, boundary = None, None, False
    command = ["sh", "-c", 'out=$1; err=$2; shift 2; exec "$@" > "$out" 2> "$err"',
               "trace", str(stdout), str(stderr), "sbcl", "--script", str(HERE / "bench-agent.lisp")]
    with ThreadPoolExecutor(max_workers=1) as executor:
        child = executor.submit(run_child, command, cwd=work, timeout=timeout,
                                env={**os.environ, "INFINITY_PROVIDER": "openrouter"})
        if len(turns) == 2:
            while not child.done():
                groups = split_infinity(read_events(trace))
                if groups and groups[0][-1].get("kind") == "outcome":
                    atomic_write_json(gate, {"run": observe(0, groups[0])})
                    boundary = True
                    break
                time.sleep(0.05)
        try:
            code, _, _ = child.result()
        except (TimeoutError, OSError) as exc:
            error = str(exc)
    elapsed = time.monotonic() - started
    if trace.is_file():
        shutil.copy2(trace, directory / "raw.jsonl")
    groups = split_infinity(read_events(trace))
    if len(turns) == 2 and not boundary and error is None:
        error = "Did not capture the build/warm boundary"
    if code not in (0, None):
        error = f"Infinity exited {code} (see stderr)"
    return groups, {"exit": code, "error": error, "seconds": elapsed,
                    "timed_out": isinstance(child.exception(), TimeoutError),
                    "warm_boundary_observed": boundary if len(turns) == 2 else None}


def invoke_omp(work, directory, turns, timeout, observe):
    command = ["omp", "--mode", "rpc", "--no-ui", "--no-session", "--no-prewalk", "--offline",
               "--auto-approve", "--model", f"openrouter/{MODEL}", "--thinking", REASONING,
               "--max-time", str(timeout), "--max-cost", str(OMP_MAX_COST)]
    started = time.monotonic()
    groups, durations = [], []
    code, error, timed_out, state, pid = None, None, False, {}, None
    with (directory / "raw.jsonl").open("wb") as trace, (directory / "stderr").open("wb") as err:
        try:
            with selectors.DefaultSelector() as selector:
                env = {**os.environ, "OPENROUTER_API_KEY": load_openrouter_key()}
                proc = subprocess.Popen(command, cwd=work, env=env, stdin=subprocess.PIPE,
                                        stdout=subprocess.PIPE, stderr=err, start_new_session=True)
                pid = proc.pid
                deadline = started + timeout
                buffer = bytearray()

                def send(kind, id_, **fields):
                    proc.stdin.write((json.dumps({"type": kind, "id": id_, **fields}) + "\n").encode())
                    proc.stdin.flush()

                def next_event():
                    while True:
                        if time.monotonic() >= deadline:
                            raise TimeoutError(f"OMP timed out after {timeout}s")
                        end = buffer.find(b"\n")
                        if end >= 0:
                            line = bytes(buffer[:end])
                            del buffer[:end + 1]
                            try:
                                event = json.loads(line)
                            except ValueError:
                                continue  # Keep non-JSON lines in the raw trace.
                            if isinstance(event, dict):
                                return event
                        elif not selector.select(max(0, deadline - time.monotonic())):
                            raise TimeoutError(f"OMP timed out after {timeout}s")
                        else:
                            data = os.read(proc.stdout.fileno(), 65536)
                            if not data:
                                return None
                            trace.write(data)
                            buffer.extend(data)

                try:
                    selector.register(proc.stdout, selectors.EVENT_READ)
                    send("get_state", "state")
                    while (event := next_event()) is not None:
                        if event.get("type") == "response" and event.get("id") == "state":
                            if not event.get("success"):
                                raise RuntimeError(event.get("error") or "OMP get_state failed")
                            info = event.get("data") or {}
                            model = info.get("model") or {}
                            state = {"thinking": info.get("thinkingLevel"), "model": model.get("id"),
                                     "provider": model.get("provider")}
                            break
                    if state != {"thinking": REASONING, "model": MODEL, "provider": "openrouter"}:
                        raise RuntimeError("OMP did not confirm the requested model/provider and max effort")
                    cost = 0
                    charged = set()
                    for index, (name, prompt, _, _) in enumerate(turns):
                        events = []
                        groups.append(events)
                        turn_started = started if not index else time.monotonic()
                        send("prompt", name, message=prompt)
                        while (event := next_event()) is not None:
                            events.append(event)
                            if event.get("type") == "response" and event.get("id") == name:
                                if not event.get("success"):
                                    raise RuntimeError(event.get("error") or "OMP prompt failed")
                            if event.get("type") == "message_end":
                                m = event.get("message") or {}
                                response = m.get("responseId")
                                if m.get("role") == "assistant" and response not in charged:
                                    spent = usage_fields(m.get("usage") or {}, True)["usd"]
                                    if spent is not None:
                                        cost += spent
                                        if response:
                                            charged.add(response)
                                    if cost >= OMP_MAX_COST and m.get("stopReason") != "stop":
                                        raise RuntimeError("OMP observed cost limit reached")
                            if event.get("type") == "agent_end" and event.get("isTerminal", True):
                                break
                        durations.append(time.monotonic() - turn_started)
                        if not events or events[-1].get("type") != "agent_end" or not events[-1].get("isTerminal", True):
                            raise RuntimeError("OMP ended before a turn completed")
                        if not observe(index, events):
                            break
                        if cost >= OMP_MAX_COST and index + 1 < len(turns):
                            raise RuntimeError("OMP observed cost limit reached before follow-up")
                    proc.stdin.close()
                    while next_event() is not None:
                        pass
                    code = proc.wait(timeout=max(0, deadline - time.monotonic()))
                    if code:
                        error = f"OMP exited {code} (see stderr)"
                finally:
                    if proc.poll() is None:
                        try:
                            os.killpg(proc.pid, signal.SIGKILL)
                        except ProcessLookupError:
                            pass
                    code = proc.wait(timeout=2)
                    proc.stdin.close()
                    proc.stdout.close()
        except (TimeoutError, subprocess.TimeoutExpired) as exc:
            error, timed_out = str(exc), True
        except (OSError, RuntimeError, ValueError) as exc:
            error = str(exc)
    return groups, {"exit": code, "error": error, "seconds": time.monotonic() - started,
                    "timed_out": timed_out, "state": state, "pid": pid, "turn_seconds": durations}


def compare_one(harness, work, directory, turns, expected, timeout, warm_input):
    directory.mkdir()
    results, runs = [], []
    omp = harness == "omp"
    invoke = invoke_omp if omp else invoke_infinity
    batches = (turns[:2], turns[2:]) if len(turns) == 3 else (turns,)
    for batch in batches:
        skipped = None
        before = None
        if batch[0][0] == "restart":
            build = results[0]
            before = build["artifact_after"]
            if not all(build["checks"].values()):
                skipped = "Build did not pass"
            elif artifact(work) != before:
                skipped = "Build artifact changed before restart"
        if before is not None and skipped is None:
            seed_restart(work)
            journal = work / ".infinity/journal.jsonl"
            if not omp and journal.is_file():
                shutil.move(journal, directory / "warm-journal.jsonl")
        scope = directory / batch[0][0]
        scope.mkdir()
        snapshots = {}

        def observe(index, events):
            prereq = snapshots[0]["artifact_after"] if index else before
            snapshot = observe_turn(work, directory, batch[index], expected, prereq)
            snapshots[index] = snapshot
            ready = turn_completed(events, omp) and all(snapshot["checks"].values())
            if ready and index == 0 and len(batch) == 2:
                (work / batch[1][3]).write_bytes(warm_input)
            return ready

        groups, process = [], {}
        if skipped is None:
            groups, process = invoke(work, scope, batch, timeout, observe)
            runs.append(process)
        prev_ms = 0
        for index, turn in enumerate(batch):
            name, prompt, _, _ = turn
            events = groups[index] if index < len(groups) else []
            if index not in snapshots:
                prereq = snapshots[0]["artifact_after"] if index else before
                snapshots[index] = observe_turn(work, directory, turn, expected, prereq)
            snapshot = snapshots[index]
            out = directory / name
            (out / "prompt.txt").write_text(prompt + "\n", encoding="utf-8")
            (out / "events.jsonl").write_text("".join(json.dumps(e) + "\n" for e in events), encoding="utf-8")
            if omp:
                models = omp_messages(events)
                outcome = models[-1] if models else {}
                max_verified = bool(models and process.get("state", {}).get("thinking") == REASONING and all(
                    e.get("model") == MODEL and e.get("provider") == "openrouter" for e in models))
                times = process.get("turn_seconds", [])
                seconds = times[index] if index < len(times) else None
                pid = process.get("pid")
                session_id = None  # RPC is ephemeral; no new_session command is sent.
                model_error = outcome.get("errorMessage")
            else:
                finished = events[-1] if events and events[-1].get("kind") == "outcome" else {}
                outcome = finished.get("event") or {}
                models = [e for e in events if e.get("kind") == "model"]
                max_verified = bool(models and all(e.get("provider") == "openrouter"
                                    and e.get("model") == MODEL and e.get("reasoning") == {"effort": REASONING}
                                    for e in models))
                end_ms = finished.get("at_ms", finished.get("ms"))
                seconds = (end_ms - prev_ms) / 1000 if end_ms is not None else None
                prev_ms = end_ms if end_ms is not None else prev_ms
                pid = finished.get("pid")
                session_id = outcome.get("session_id")
                model_error = outcome.get("error")
            checks = snapshot["checks"]
            checks.update(completed=turn_completed(events, omp), max_verified=max_verified)
            evidence = None
            if name in ("warm", "restart"):
                previous = results[0]
                same = name == "warm"
                checks["process_boundary_verified"] = bool(
                    previous["pid"] and pid and (pid == previous["pid"]) == same
                )
                if not omp:
                    checks["session_boundary_verified"] = bool(
                        previous["session_id"] and session_id
                        and (session_id == previous["session_id"]) == same
                    )
                evidence = reuse_evidence(events, turn, snapshot["artifact_before"], omp)
                if evidence["status"] == "not_observed" and all(checks.values()):
                    evidence["status"] = "inferred_from_exact_output_and_unchanged_artifact"
            result = {"turn": name, "seconds": seconds, "pid": pid, "session_id": session_id,
                      "skipped": skipped or (
                          "Build did not pass" if name == "warm" and not events
                          and not all(results[0]["checks"].values()) else None),
                      "error": model_error,
                      **snapshot, **summarize(events, omp), "reuse_evidence": evidence}
            results.append(result)
            atomic_write_json(out / "summary.json", result)
    return {
        "harness": harness, "runs": runs, "turns": results,
        "seconds": sum(process["seconds"] for process in runs),
        "warm_session": "same process and conversation" if len(turns) == 3 else None,
        "restart_session": "new process and conversation in the same workspace" if len(turns) == 3 else None,
        "cost_source": "OMP OpenRouter usage.cost.total (estimates not distinguished in trace)" if omp
                       else "OpenRouter usage.cost",
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("workload", choices=("log-stats", "reuse"), default="log-stats", nargs="?")
    parser.add_argument("--infinity-only", action="store_true", help="skip OMP for a source ablation")
    parser.add_argument("--source", type=Path, default=ROOT, help="repository snapshot with src/load.lisp")
    parser.add_argument("--output", type=Path, help="new directory for traces and summary")
    parser.add_argument("--timeout", type=int, default=TIMEOUT, help="per-process deadline, 1–120 seconds")
    args = parser.parse_args()
    if not 1 <= args.timeout <= TIMEOUT:
        parser.error("--timeout must be between 1 and 120 seconds")
    source = args.source.resolve()
    if not regular_in(source, "src/load.lisp"):
        parser.error("--source must contain a regular src/load.lisp")
    if args.output:
        output = args.output.resolve()
        output.mkdir(mode=0o700, parents=True)
    else:
        base = ROOT / ".evaluations"
        base.mkdir(exist_ok=True)
        output = Path(tempfile.mkdtemp(prefix=f"harness-compare-{args.workload}-", dir=base))
    results = []
    with tempfile.TemporaryDirectory(prefix="harness-work-") as tmp:
        staging = Path(tmp) / "seed"
        turns, expected = seed(staging, source, args.workload)
        warm_input = None
        if args.workload == "reuse":
            warm_log = staging / turns[1][3]
            warm_input = warm_log.read_bytes()
            warm_log.unlink()
        for harness in (("infinity",) if args.infinity_only else ("omp", "infinity")):
            work = Path(tmp) / harness
            shutil.copytree(staging, work)
            try:
                result = compare_one(harness, work, output / harness, turns, expected, args.timeout, warm_input)
            except OSError as exc:
                result = {"harness": harness, "error": str(exc)}
            results.append(result)
    summary = {"workload": args.workload, "source": str(source), "model": MODEL,
               "reasoning": REASONING, "timeout_seconds_per_process": args.timeout,
               "omp_max_usd_per_process": OMP_MAX_COST, "harnesses": results}
    atomic_write_json(output / "summary.json", summary)
    print(json.dumps(summary, indent=2))
    print(f"Artifacts: {output}")
    return int(not all(
        "runs" in result and all(run["exit"] == 0 and not run["error"] for run in result["runs"])
        and all(all(turn["checks"].values()) for turn in result["turns"]) for result in results
    ))


if __name__ == "__main__":
    raise SystemExit(main())
