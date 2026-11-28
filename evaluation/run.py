#!/usr/bin/env python3
"""Run repeated tasks in isolated workspaces. Resume by reusing the output directory."""
import argparse
import difflib
import json
import os
import subprocess
import tempfile
from pathlib import Path
from tasks import TASKS, checks

ROOT = Path(__file__).resolve().parents[1]

def run(task, trial, out, revision, control):
    prompt, before, updates, _ = TASKS[task]
    trace_id = f"{revision[:10]}-{task}-{trial}"
    if control:
        trace_id += "-rule"
    dest = out / f"{trace_id}.json"
    if dest.exists():
        return
    with tempfile.TemporaryDirectory() as directory:
        work = Path(directory)
        for path, contents in before.items():
            file = work / path
            file.parent.mkdir(exist_ok=True, parents=True)
            file.write_bytes(contents.encode("utf-8"))
        hidden = work / ".infinity"
        hidden.mkdir()
        (hidden / "prompt").write_text(prompt)
        subprocess.run(["sbcl", "--script", ROOT / "evaluation/run.lisp"], cwd=work, check=True,
                       env=os.environ | {"INFINITY_EVAL_CONTROL": control or ""})
        events = [json.loads(line) for line in (hidden / "events").read_text().splitlines()]
        outcome = events[-1]
        assert outcome["kind"] == "outcome"
        actual = {str(p.relative_to(work)): p.read_bytes().decode("utf-8") for p in work.rglob("*")
                  if p.is_file() and not any(s.startswith(".") for s in p.relative_to(work).parts)}
        reply = outcome["event"].get("text", "")
        verified, unintended = checks(task, actual, reply, events,
                                      outcome["event"]["event"] == "assistant.completed")
        diff = {p: "".join(difflib.unified_diff(before.get(p, "").splitlines(True),
                                                actual.get(p, "").splitlines(True), "before", "after"))
                for p in sorted(actual.keys() | before.keys()) if actual.get(p) != before.get(p)}
        data = dict(id=trace_id, revision=revision, task=task, trial=trial, prompt=prompt,
                    before=before, expected=before | updates, diff=diff, events=events,
                    reply=reply, checks=verified, unintended=unintended, ms=outcome["ms"])
        tmp = dest.with_suffix(".tmp")
        tmp.write_text(json.dumps(data, indent=2))
        tmp.replace(dest)
        print(trace_id, "PASS" if all(verified.values()) else "FAIL", flush=True)

if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("out", type=Path)
    parser.add_argument("--trials", type=int, default=3)
    parser.add_argument("--control", choices=["rule"], help="Evaluation-only named-service grep control")
    parser.add_argument("--swe-bench", nargs=2, metavar=("BASELINE", "CANDIDATE"),
                        help="Run the fixed Verified sample at two Git revisions")
    parser.add_argument("--polyglot", nargs=3, metavar=("BASELINE", "CANDIDATE", "EXERCISE_REPO"),
                        help="Grade three fixed Python exercises from a local Aider Polyglot clone")
    parser.add_argument("--terminal-bench", nargs="+", metavar="ARG",
                        help="BASELINE CANDIDATE TASK_ID [TASK_ID ...] for terminal-bench-core@0.1.1")
    args = parser.parse_args()
    if args.terminal_bench:
        if len(args.terminal_bench) < 3:
            parser.error("--terminal-bench requires two revisions and at least one task ID")
        from public import terminal
        terminal(args.out, args.terminal_bench[:2], args.terminal_bench[2:])
        raise SystemExit
    if args.polyglot:
        from public import polyglot
        polyglot(args.out, args.polyglot[:2], Path(args.polyglot[2]).resolve())
        raise SystemExit
    if args.swe_bench:
        from public import run_pair
        run_pair(args.out, args.swe_bench)
        raise SystemExit
    if args.trials < 1:
        parser.error("--trials must be positive")
    revision = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=ROOT, text=True).strip()
    args.out.mkdir(parents=True, exist_ok=True)
    for trial in range(1, args.trials + 1):
        for task in TASKS:
            run(task, trial, args.out, revision, args.control)
