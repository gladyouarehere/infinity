"""Fixed SWE-bench Verified paired evaluation."""
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time

HERE = Path(__file__).resolve().parent
DATASET = "princeton-nlp/SWE-bench_Verified"
SNAPSHOT = "c104f840cc67f8b6eec6f759ebc8b2693d585d4a"
MODEL = "deepseek/deepseek-v4.1-flash-1017"
EFFORT = "max"
BUDGET = 100_000


def command(*args, cwd=None):
    return subprocess.check_output(args, cwd=cwd, text=True)


def save(path, value):
    tmp = path.with_suffix(".tmp")
    tmp.write_text(json.dumps(value, indent=2) + "\n")
    tmp.replace(path)


def snapshot(source, revision, target):
    command("git", "clone", "--quiet", "--no-checkout", "--no-hardlinks", source, target)
    command("git", "checkout", "--quiet", "--detach", revision, cwd=target)


def commit_subject(revision):
    try:
        return command("git", "show", "-s", "--format=%s", revision, cwd=HERE).strip()
    except subprocess.CalledProcessError:
        return ""


def agent_turn(work, harness, prompt, key):
    hidden = work / ".infinity"
    hidden.mkdir()
    (hidden / "prompt").write_text(prompt)
    proc = subprocess.run(["sbcl", "--script", harness / "evaluation/run.lisp"], cwd=work,
                          stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
                          env=os.environ | {"OPENROUTER_API_KEY": key, "INFINITY_EVAL_CONTROL": "",
                              "INFINITY_PUBLIC_AGENT": str(HERE / "public-agent.lisp"),
                              "INFINITY_BENCH_MODEL": MODEL, "INFINITY_BENCH_EFFORT": EFFORT,
                              "INFINITY_TOKEN_BUDGET": str(BUDGET)})
    if proc.returncode != 0:
        tail = "\n".join(proc.stdout.splitlines()[-30:])
        if tail:
            print(tail, file=sys.stderr)
        raise subprocess.CalledProcessError(proc.returncode, proc.args, output=proc.stdout)
    events = [json.loads(line) for line in (hidden / "events").read_text().splitlines()]
    if not events or events[-1]["kind"] != "outcome":
        raise ValueError("Incomplete agent trace")
    errors = [e.get("error") for e in events if e["kind"] == "model"
              and e.get("error") not in (None, "Issue token budget exhausted",
                                         "OpenRouter stopped producing a reply (length).",
                                         "OpenRouter returned no reply text.")]
    if errors:
        raise RuntimeError(f"Provider failed during benchmark: {errors[0]}")
    return events


def attempt(harness, row, cache, key):
    repo = cache / row["repo"].replace("/", "__")
    if not repo.exists():
        command("git", "clone", "--bare", "--quiet", "https://github.com/" + row["repo"] + ".git", repo)
    with tempfile.TemporaryDirectory() as tmp:
        work = Path(tmp) / "issue"
        snapshot(repo, row["base_commit"], work)
        # Expose only the base tree to the agent, including through Git tools.
        shutil.rmtree(work / ".git")
        command("git", "init", "-q", cwd=work)
        command("git", "add", "-f", ".", cwd=work)
        command("git", "-c", "user.name=benchmark", "-c", "user.email=bench@localhost",
                "commit", "-qm", "base", cwd=work)
        base = command("git", "rev-parse", "HEAD", cwd=work).strip()
        events = agent_turn(work, harness, row["problem_statement"], key)
        command("git", "add", "-A", "--", ".", ":(exclude).infinity", cwd=work)
        patch = command("git", "diff", "--cached", "--binary", base, "--", ".", ":(exclude).infinity", cwd=work)
        return dict(instance_id=row["instance_id"], patch=patch, events=events)


def run_grader(dest, ids):
    log_path = dest / "grader.log"
    with log_path.open("w", encoding="utf-8") as log:
        proc = subprocess.run(
            [sys.executable, "-m", "swebench.harness.run_evaluation",
             "--dataset_name", DATASET, "--predictions_path", "predictions.json",
             "--run_id", "official", "--instance_ids", *ids],
            cwd=dest, stdout=log, stderr=subprocess.STDOUT,
        )
    if proc.returncode != 0:
        print("failed", flush=True)
        tail = "\n".join(log_path.read_text(encoding="utf-8", errors="replace").splitlines()[-30:])
        if tail:
            print(tail, file=sys.stderr)
        raise RuntimeError(f"SWE-bench grader failed (full log: {log_path})")


def run_pair(out, refs):
    from compare import key
    os.environ.setdefault("HF_HUB_DISABLE_PROGRESS_BARS", "1")
    from datasets import load_dataset
    from datasets.utils import logging as datasets_logging
    datasets_logging.set_verbosity_error()
    datasets_logging.disable_progress_bar()
    import swebench.harness.run_evaluation  # Check grader availability before spending.
    subprocess.run(["docker", "info"], check=True, stdout=subprocess.DEVNULL)
    revisions = [command("git", "rev-parse", "--verify", ref + "^{commit}", cwd=HERE).strip() for ref in refs]
    if len(set(revisions)) != 2:
        raise ValueError("Choose two distinct harness revisions")
    rows = sorted(load_dataset(DATASET, revision=SNAPSHOT, split="test"),
                  key=lambda row: hashlib.sha256(row["instance_id"].encode()).digest())[:20]
    config = dict(dataset=DATASET, snapshot=SNAPSHOT, model=MODEL, effort=EFFORT,
                  budget=BUDGET, ids=[row["instance_id"] for row in rows])
    out = out.resolve()
    out.mkdir(parents=True, exist_ok=True)
    credential = key()

    print(f"SWE-bench Verified ({len(rows)} issues)")
    for label, revision in zip(("Baseline", "Candidate"), revisions):
        subject = commit_subject(revision)
        suffix = f"  {subject}" if subject else ""
        print(f"  {label:<9} {revision[:7]}{suffix}")
    print(flush=True)

    with tempfile.TemporaryDirectory() as tmp:
        cache = Path(tmp)
        for side, label, revision in zip(("baseline", "candidate"), ("Baseline", "Candidate"), revisions):
            dest = out / side
            dest.mkdir(exist_ok=True)
            manifest = dest / "manifest.json"
            settings = config | {"revision": revision}
            if manifest.exists() and json.loads(manifest.read_text()) != settings:
                raise ValueError(f"Incompatible existing run at {dest}")
            save(manifest, settings)
            harness = cache / revision
            snapshot(HERE.parent, revision, harness)
            shutil.copyfile(HERE / "run.lisp", harness / "evaluation/run.lisp")
            shutil.copyfile(HERE / "agent-settings.lisp", harness / "evaluation/agent-settings.lisp")

            cached = sum((dest / (row["instance_id"] + ".json")).exists() for row in rows)
            remaining = len(rows) - cached
            if remaining == 0:
                print(f"{label} ({revision[:7]}): all {len(rows)} cached", flush=True)
            elif cached:
                print(f"{label} ({revision[:7]}): {cached} cached, running {remaining}", flush=True)
            else:
                print(f"{label} ({revision[:7]}):", flush=True)

            predictions = []
            for idx, row in enumerate(rows, 1):
                issue_id = row["instance_id"]
                path = dest / (issue_id + ".json")
                if not path.exists():
                    print(f"  [{idx:2d}/{len(rows)}] {issue_id} ... ", end="", flush=True)
                    started = time.monotonic()
                    record = attempt(harness, row, cache, credential)
                    save(path, record)
                    elapsed = time.monotonic() - started
                    status = "patch" if record["patch"].strip() else "empty patch"
                    print(f"{status} ({elapsed:.0f}s)", flush=True)
                else:
                    record = json.loads(path.read_text())
                predictions.append(dict(instance_id=issue_id, model_patch=record["patch"],
                                        model_name_or_path=revision))
            save(dest / "predictions.json", predictions)
            print(f"  Grading {label.lower()}... ", end="", flush=True)
            run_grader(dest, config["ids"])
            print("done", flush=True)
    print(flush=True)
    report(out / "baseline", out / "candidate", out)


def _format_cost(run):
    exact = run["usd"]
    amount = exact if exact is not None else run["recorded_usd"]
    if amount is None:
        return "—"
    prefix = "" if exact is not None else "~"
    if 0 < amount < 0.01:
        return f"{prefix}${amount:.4f}"
    return f"{prefix}${amount:.2f}"


def _verdict(result):
    baseline, candidate = result["runs"]
    size = len(result["settings"]["ids"])
    base_n = len(baseline["solved"])
    cand_n = len(candidate["solved"])
    delta = cand_n - base_n
    delta_pct = (delta / size) if size else 0.0
    if delta > 0:
        return f"Candidate is better (+{delta} solved, +{delta_pct:.0%})"
    if delta < 0:
        return f"Candidate is worse ({delta} solved, {delta_pct:.0%})"
    gained, lost = len(result["fail_to_pass"]), len(result["pass_to_fail"])
    if gained or lost:
        return f"Tie ({cand_n}/{size} solved, +{gained} / -{lost})"
    return f"Tie ({cand_n}/{size} solved)"


def format_comparison(result):
    baseline, candidate = result["runs"]
    size = len(result["settings"]["ids"])
    verdict = _verdict(result)

    rows = []
    for label, run in (("Baseline", baseline), ("Candidate", candidate)):
        solved = len(run["solved"])
        rows.append((label, f"`{run['revision'][:7]}`", f"{solved}/{size} ({run['resolution_rate']:.0%})", _format_cost(run)))

    headers = ("Revision", "Commit", "Solved", "Cost")
    widths = [max(len(h), *(len(r[i]) for r in rows)) for i, h in enumerate(headers)]
    align = ("<", "<", ">", ">")

    def fmt_row(cells):
        return "| " + " | ".join(f"{c:{a}{w}}" for c, a, w in zip(cells, align, widths)) + " |"

    sep = "| " + " | ".join(
        ("-" * (w - 1) + ":") if a == ">" else ("-" * w) for a, w in zip(align, widths)
    ) + " |"

    lines = ["# SWE-bench Verified", "", f"**Result:** {verdict}", "", fmt_row(headers), sep]
    lines.extend(fmt_row(r) for r in rows)

    groups = [
        ("Newly solved", result["fail_to_pass"]),
        ("Regressions", result["pass_to_fail"]),
        ("Solved by both", sorted(set(baseline["solved"]) & set(candidate["solved"]))),
    ]
    for title, issues in groups:
        if issues:
            lines.extend(["", f"## {title} ({len(issues)})", ""])
            lines.extend(f"- `{issue}`" for issue in issues)
    return "\n".join(lines) + "\n"


def format_terminal(result, report_path):
    baseline, candidate = result["runs"]
    size = len(result["settings"]["ids"])
    lines = [f"SWE-bench Verified — {_verdict(result)}", ""]
    for label, run in (("Baseline", baseline), ("Candidate", candidate)):
        solved = len(run["solved"])
        pct = f"{run['resolution_rate']:.0%}"
        lines.append(f"  {label:<9}  {run['revision'][:7]}   {solved:>{len(str(size))}}/{size} solved ({pct:>4})   {_format_cost(run)}")

    for title, issues in (("Newly solved", result["fail_to_pass"]), ("Regressions", result["pass_to_fail"])):
        if issues:
            lines.extend(["", f"  {title} ({len(issues)}):"])
            lines.extend(f"    - {issue}" for issue in issues)

    try:
        display_path = report_path.relative_to(Path.cwd())
    except ValueError:
        display_path = report_path
    lines.extend(["", f"Report: {display_path}"])
    return "\n".join(lines)


def report(left, right, out):
    sides = []
    summaries = []
    for directory in (left, right):
        config = json.loads((directory / "manifest.json").read_text())
        revision = config.pop("revision")
        if sides and config != sides[0][0]:
            raise ValueError("Mismatched benchmark settings")
        grade_path = directory / "logs/run_evaluation/official/results.json"
        if not grade_path.exists():
            grade_path = directory / f"{revision}.official.json"
        grades = json.loads(grade_path.read_text())
        if grades.get("infra_failure_ids") or grades.get("error_ids"):
            raise ValueError(f"Official grader errors in {directory}")
        solved = set(grades["resolved_ids"])
        graded = solved | set(grades["unresolved_ids"]) | set(grades["empty_patch_ids"])
        if graded != set(config["ids"]) or len(graded) != 20:
            raise ValueError(f"Incomplete official grades in {directory}")
        calls = [event for issue in graded for event in
                 json.loads((directory / (issue + ".json")).read_text())["events"]
                 if event["kind"] in ("model", "decision") and event.get("error") != "Issue token budget exhausted"]
        usage = [event.get("usage") or {} for event in calls]
        def total(field):
            return sum(u[field] for u in usage) if all(isinstance(u.get(field), (int, float)) for u in usage) else None
        cost = total("cost")
        summaries.append(dict(revision=revision, solved=sorted(solved), resolution_rate=len(solved)/len(graded),
                              tokens=total("total_tokens"), usd=cost,
                              recorded_tokens=sum(u.get("total_tokens") or 0 for u in usage),
                              recorded_usd=sum(u.get("cost") or 0 for u in usage),
                              usd_per_solved=cost/len(solved) if cost is not None and solved else None))
        sides.append((config, solved))
    result = dict(settings=config, runs=summaries, pass_to_fail=sorted(sides[0][1]-sides[1][1]),
                  fail_to_pass=sorted(sides[1][1]-sides[0][1]))
    out.mkdir(parents=True, exist_ok=True)
    save(out / "comparison.json", result)
    summary = format_comparison(result)
    path = out / "comparison.md"
    path.write_text(summary, encoding="utf-8")
    print(format_terminal(result, path))


POLYGLOT = "7e0611e77b54e2dea774cdc0aa00cf9f7ed6144f"


def polyglot(out, refs, exercises):
    from compare import key
    subprocess.run(["docker", "info"], check=True, stdout=subprocess.DEVNULL)
    credential = key()
    with tempfile.TemporaryDirectory() as tmp:
        temp = Path(tmp)
        source = temp / "exercises"
        snapshot(exercises, POLYGLOT, source)
        for ref in refs:
            revision = command("git", "rev-parse", "--verify", ref + "^{commit}", cwd=HERE).strip()
            harness = temp / revision
            snapshot(HERE.parent, revision, harness)
            shutil.copyfile(HERE / "run.lisp", harness / "evaluation/run.lisp")
            shutil.copyfile(HERE / "agent-settings.lisp", harness / "evaluation/agent-settings.lisp")
            for name in ("zipper", "wordy", "zebra-puzzle"):
                original = source / "python/exercises/practice" / name
                work = harness.parent / f"{revision}-{name}"
                work.mkdir()
                solution = name.replace("-", "_") + ".py"
                shutil.copy(original / solution, work)
                prompt = "\n".join(p.read_text() for p in sorted((original / ".docs").glob("instructions*.md")))
                events = agent_turn(work, harness, prompt, credential)
                shutil.copy(original / (solution[:-3] + "_test.py"), work)
                test = subprocess.run(["docker", "run", "--rm", "--network=none", "--read-only",
                                       "-v", f"{work}:/work:ro", "-w", "/work", "python:3.12-slim",
                                       "python", "-B", "-m", "unittest", "discover", "-p", "*_test.py"],
                                      capture_output=True, text=True, timeout=180)
                if test.returncode not in (0, 1):
                    raise RuntimeError(test.stderr)
                dest = out / revision
                dest.mkdir(parents=True, exist_ok=True)
                save(dest / (name + ".json"), dict(task=name, snapshot=POLYGLOT, revision=revision,
                     model=MODEL, effort=EFFORT, budget=BUDGET, passed=test.returncode == 0,
                     test_output=test.stdout + test.stderr, solution=(work / solution).read_text(),
                     failed_edits=[e for e in events if e["kind"] == "tool" and
                                   e["status"] == "error" and '"edit"' in e["attempt"]], events=events))


def terminal(out, refs, task_ids):
    from compare import key
    with tempfile.TemporaryDirectory() as tmp:
        for ref in refs:
            revision = command("git", "rev-parse", "--verify", ref + "^{commit}", cwd=HERE).strip()
            harness = Path(tmp) / revision
            snapshot(HERE.parent, revision, harness)
            for name in ("run.lisp", "public-agent.lisp"):
                shutil.copyfile(HERE / name, harness / "evaluation" / name)
            dest = out.resolve() / revision
            dest.mkdir(parents=True, exist_ok=False)
            args = ["tb", "run", "--dataset", "terminal-bench-core@0.1.1",
                    "--agent-import-path", "terminal_agent:InfinityAgent",
                    "--output-path", str(dest), "--run-id", "official"]
            for task in task_ids:
                args.extend(["--task-id", task])
            subprocess.run(args, check=True, env=os.environ | {
                "PYTHONPATH": os.pathsep.join([str(HERE), os.getenv("PYTHONPATH", "")]),
                "OPENROUTER_API_KEY": key(), "INFINITY_BENCH_MODEL": MODEL,
                "INFINITY_BENCH_EFFORT": EFFORT, "INFINITY_TOKEN_BUDGET": str(BUDGET),
                "INFINITY_TERMINAL_HARNESS": str(harness)})
            trials = json.loads((dest / "official/results.json").read_text())["results"]
            if sorted(t["task_id"] for t in trials) != sorted(task_ids):
                raise ValueError("Terminal-Bench returned an incomplete task set")
            usage = [json.loads(p.read_text()) for p in dest.rglob("infinity-usage.json")]
            if len(usage) != len(trials):
                raise ValueError("Incomplete Terminal-Bench usage")
            save(dest / "summary.json", dict(revision=revision, model=MODEL, effort=EFFORT,
                 dataset="terminal-bench-core@0.1.1", tasks=task_ids, budget=BUDGET,
                 resolution_rate=sum(t["is_resolved"] is True for t in trials)/len(trials),
                 tokens=sum(u["tokens"] for u in usage), usd=sum(u["usd"] for u in usage)))
