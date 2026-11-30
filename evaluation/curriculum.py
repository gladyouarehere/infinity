#!/usr/bin/env python3
"""Self-improvement curriculum: short benchmark levels that get harder only after Infinity improves.

  baseline  run OMP once per level and store evaluation/baselines/<level>.json
  run       run Infinity on the current level, judge it against the accepted reference,
            update the state and print what to do next
  status    print the current level, references and baselines

Each level has a train task to optimize and, except the last, a holdout task of the same kind
that must not regress, so gains have to generalize. Delete .evaluations/curriculum/state.json
to start over.
"""
import argparse
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timezone
import hashlib
import json
import subprocess
import sys
import time

from bench_runner import HERE, ROOT, atomic_write_json
from harness_compare import MODEL, REASONING, SOLVED_STATUSES, run_workload

LEVELS = (
    {"name": "1-answer", "train": "count-errors", "holdout": "sum-amounts"},
    {"name": "2-edit", "train": "set-retries", "holdout": "set-port"},
    {"name": "3-transform", "train": "log-stats", "holdout": "csv-totals"},
    {"name": "4-fix", "train": "code-fix", "holdout": "slug-fix"},
    {"name": "5-reuse", "train": "reuse", "holdout": None},
    {"name": "6-repo", "train": "cart-discount", "holdout": "ledger-cents"},
)
BASELINES = HERE / "baselines"
STATE = ROOT / ".evaluations" / "curriculum" / "state.json"
TRIALS = 10  # enough to expose a task that fails one run in five
PLATEAU = 3  # rejected candidates in a row before a level counts as exhausted
GAIN = 0.9  # with equal model calls, median cost or time must drop by at least 10 %
DEFAULT_MODE, DEFAULT_PIN = "controlled", "deepinfra"
METRICS = ("model_calls", "tool_calls", "tool_errors", "seconds", "usd")
NEXT = {
    "reference": "Reference recorded for this level. Find the largest avoidable cost in median_trial_calls "
                 "and failures, change your source under src/, then run again.",
    "keep": "Kept: activate the changed files in your running image and commit them, then look for the "
            "next avoidable cost.",
    "revert": "Not better: restore the files you changed since your last commit (git restore), then try "
              "a different change.",
}


def tasks_of(level):
    return [task for task in (level["train"], level["holdout"]) if task]


def run_level(level, harness, trials, mode, pin, output):
    """Run every task of LEVEL for one harness concurrently; return ({task: aggregate}, {task: summary})."""
    with ThreadPoolExecutor(max_workers=2) as pool:
        futures = {task: pool.submit(run_workload, task, harnesses=(harness,), trials=trials, mode=mode,
                                     pin_provider=pin if mode == "controlled" else None,
                                     output=output / task, quiet=True)
                   for task in tasks_of(level)}
        summaries = {task: future.result() for task, future in futures.items()}
    return {task: s["aggregate"].get(harness, {"trials": 0, "solved": 0}) for task, s in summaries.items()}, summaries


def solve_rate(agg):
    return agg.get("solved", 0) / agg["trials"] if agg.get("trials") else 0.0


def judge(candidate, reference, train):
    """Return (verdict, reason) for candidate task aggregates against the accepted reference.

    Model calls are the primary metric: they drive time and cost and do not depend on provider
    cache warmth. No task may lose solve rate and holdout tasks may not need more calls.
    """
    if reference is None:
        return "reference", "first run on this level"

    def calls(agg):
        return agg.get("median_model_calls")

    worse = [task for task in reference if solve_rate(candidate[task]) < solve_rate(reference[task])]
    if worse:
        return "revert", "lower solve rate on " + ", ".join(worse)
    regressed = [task for task in reference if task != train
                 and None not in (calls(candidate[task]), calls(reference[task]))
                 and calls(candidate[task]) > calls(reference[task])]
    if regressed:
        return "revert", "more model calls on holdout " + ", ".join(regressed)
    better = [task for task in reference if solve_rate(candidate[task]) > solve_rate(reference[task])]
    if better:
        return "keep", "higher solve rate on " + ", ".join(better)
    new, old = candidate[train], reference[train]
    if None in (calls(new), calls(old)):
        return "revert", f"{train}: no solved trial to compare"
    if calls(new) < calls(old):
        return "keep", f"{train}: median model calls {calls(old):g} -> {calls(new):g}"
    for key, label in (("median_usd", "cost"), ("median_seconds", "time")):
        pair = (new.get(key), old.get(key))
        if calls(new) == calls(old) and None not in pair and pair[0] <= GAIN * pair[1]:
            return "keep", f"{train}: same calls, median {label} {pair[1]:.5g} -> {pair[0]:.5g}"
    return "revert", f"{train}: no gain (median model calls {calls(old):g} -> {calls(new):g})"


def parity_gaps(aggregates, omp):
    """What keeps the level from beating OMP: an unsolved trial, or median calls, time or cost above OMP's."""
    if not omp:
        return ["no OMP baseline"]
    gaps = []
    for task, agg in aggregates.items():
        target = omp.get(task) or {}
        if not agg.get("trials") or agg.get("solved") != agg["trials"]:
            gaps.append(f"{task}: solved {agg.get('solved', 0)}/{agg.get('trials', 0)}")
        for key, label in (("median_model_calls", "model calls"), ("median_seconds", "seconds"),
                           ("median_usd", "cost")):
            mine, theirs = agg.get(key), target.get(key)
            if mine is None or theirs is None or mine > theirs:
                gaps.append(f"{task}: {label} {mine} vs OMP {theirs}")
    return gaps


def git(*args):
    return subprocess.run(["git", *args], cwd=ROOT, capture_output=True, text=True)


def grader_changed(commit):
    """True when evaluation/ differs from COMMIT in any way: the improving agent must not grade itself."""
    return (git("diff", "--quiet", commit, "--", "evaluation").returncode != 0
            or bool(git("ls-files", "--others", "--exclude-standard", "--", "evaluation").stdout.strip()))


def src_fingerprint():
    digest = hashlib.sha256()
    for path in sorted((ROOT / "src").rglob("*.lisp")):
        digest.update(path.relative_to(ROOT).as_posix().encode() + b"\0" + path.read_bytes() + b"\0")
    return digest.hexdigest()[:16]


def load_state():
    if STATE.is_file():
        return json.loads(STATE.read_text(encoding="utf-8"))
    return {"grader_commit": git("rev-parse", "HEAD").stdout.strip(), "level": 0, "levels": {}}


def load_baseline(level):
    path = BASELINES / f"{level['name']}.json"
    return json.loads(path.read_text(encoding="utf-8")) if path.is_file() else None


def medians(agg):
    if not agg:
        return None
    return {"solved": f"{agg.get('solved', 0)}/{agg.get('trials', 0)}",
            **{key: agg.get("median_" + key) for key in METRICS}}


def trial_calls(result):
    turns = result.get("turns", [])
    if len(turns) == 1:
        return turns[0].get("calls", [])
    return [f"{turn['turn']}: {line}" for turn in turns for line in turn.get("calls", [])]


def task_report(role, summary, harness, reference, omp):
    """Medians next to reference and OMP, the call log of the median solved trial, and failures."""
    results = [h for trial in summary["trials"] for h in trial["harnesses"] if h["harness"] == harness]
    solved = sorted((r for r in results if r.get("status") in SOLVED_STATUSES),
                    key=lambda r: sum(t.get("model_calls") or 0 for t in r.get("turns", [])))
    failures = [{
        "trial": index + 1,
        "status": result.get("status"),
        "errors": [e for e in [result.get("error"), *(run.get("error") for run in result.get("runs", [])),
                               *(turn.get("error") for turn in result.get("turns", []))] if e],
        "failed_checks": [f"{turn['turn']}:{key}" for turn in result.get("turns", [])
                          for key, ok in turn.get("checks", {}).items() if not ok],
        "wrong_outputs": [p for turn in result.get("turns", []) for p in turn.get("wrong_outputs", [])],
        "unexpected_changes": [p for turn in result.get("turns", []) for p in turn.get("unexpected_changes", [])],
        "calls": trial_calls(result),
    } for index, result in enumerate(results) if result.get("status") not in SOLVED_STATUSES][:2]
    return {"role": role, **(medians(summary["aggregate"].get(harness)) or {}),
            "reference": medians(reference), "omp": medians(omp),
            "median_trial_calls": trial_calls(solved[len(solved) // 2]) if solved else [],
            "failures": failures}


def emit(result, code):
    print(json.dumps(result, indent=2))
    return code


def cmd_run(args):
    state = load_state()
    if grader_changed(state["grader_commit"]):
        return emit({"verdict": "grader_changed",
                     "next": f"evaluation/ differs from {state['grader_commit'][:12]}; restore it with git. "
                             "Nothing was recorded."}, 2)
    if state["level"] >= len(LEVELS):
        return emit({"verdict": "done", "next": "All levels are finished."}, 0)
    level = LEVELS[state["level"]]
    baseline = load_baseline(level)
    mode = baseline["mode"] if baseline else DEFAULT_MODE
    pin = baseline["pin_provider"] if baseline else DEFAULT_PIN
    stamp = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    out = STATE.parent / f"{stamp}-{level['name']}"
    started = time.monotonic()
    candidate, summaries = run_level(level, "infinity", args.trials, mode, pin, out)
    entry = state["levels"].setdefault(level["name"], {"reference": None, "rejected": 0, "history": []})
    previous = entry["reference"]
    verdict, reason = judge(candidate, previous, level["train"])
    if verdict == "revert":
        entry["rejected"] += 1
    else:
        entry["reference"], entry["rejected"] = candidate, 0
    omp = (baseline or {}).get("tasks", {})
    gaps = parity_gaps(entry["reference"], omp)
    promoted = not gaps or entry["rejected"] >= PLATEAU
    src = src_fingerprint()
    entry["history"].append({"at": stamp, "verdict": verdict, "reason": reason, "src": src,
                             "run": str(out), "tasks": candidate})
    advice = NEXT[verdict]
    if promoted:
        state["level"] += 1
        upcoming = LEVELS[state["level"]]["name"] if state["level"] < len(LEVELS) else "nothing (all levels done)"
        why = "at or below OMP on calls, time and cost" if not gaps else f"no gain in {PLATEAU} tries"
        advice += f" Level {level['name']} is finished ({why}); the next run uses {upcoming}."
    atomic_write_json(STATE, state)
    result = {
        "level": level["name"], "verdict": verdict, "reason": reason, "next": advice,
        "promoted": promoted, "rejected_in_a_row": entry["rejected"], "gaps_to_omp": gaps,
        "seconds": round(time.monotonic() - started, 1), "src": src, "run": str(out),
        "baseline": f"{mode} {pin}" if baseline else "missing: run `curriculum.py baseline` for OMP numbers",
        "tasks": {task: task_report("train" if task == level["train"] else "holdout", summaries[task],
                                    "infinity", (previous or {}).get(task), omp.get(task))
                  for task in tasks_of(level)},
    }
    atomic_write_json(out / "report.json", result)
    return emit(result, 0)


def cmd_baseline(args):
    version = subprocess.run(["omp", "--version"], capture_output=True, text=True).stdout.strip()
    stamp = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    chosen = [level for level in LEVELS if not args.levels or level["name"] in args.levels]
    for level in chosen:
        aggregates, _ = run_level(level, "omp", args.trials, args.mode, args.pin_provider,
                                  STATE.parent / f"baseline-{stamp}" / level["name"])
        data = {"level": level["name"], "harness": "omp", "omp_version": version, "model": MODEL,
                "reasoning": REASONING, "mode": args.mode,
                "pin_provider": args.pin_provider if args.mode == "controlled" else None,
                "trials": args.trials, "created": stamp, "tasks": aggregates}
        atomic_write_json(BASELINES / f"{level['name']}.json", data)
        print(json.dumps({level["name"]: {task: medians(agg) for task, agg in aggregates.items()}}), flush=True)
    return 0


def cmd_status(_args):
    state = load_state()
    levels = {}
    for level in LEVELS:
        entry = state["levels"].get(level["name"], {})
        baseline = load_baseline(level) or {}
        levels[level["name"]] = {
            "tasks": tasks_of(level),
            "omp": {task: medians(agg) for task, agg in baseline.get("tasks", {}).items()},
            "reference": {task: medians(agg) for task, agg in (entry.get("reference") or {}).items()},
            "runs": len(entry.get("history", [])), "rejected_in_a_row": entry.get("rejected", 0),
        }
    current = LEVELS[state["level"]]["name"] if state["level"] < len(LEVELS) else "done"
    return emit({"current": current, "grader_commit": state["grader_commit"], "levels": levels}, 0)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest="command", required=True)
    base = commands.add_parser("baseline", help="run OMP once per level and store the medians")
    base.add_argument("--levels", nargs="*", choices=[level["name"] for level in LEVELS])
    base.add_argument("--trials", type=int, default=TRIALS)
    base.add_argument("--mode", choices=("everyday", "controlled"), default=DEFAULT_MODE)
    base.add_argument("--pin-provider", default=DEFAULT_PIN)
    run = commands.add_parser("run", help="measure Infinity on the current level and judge the change")
    run.add_argument("--trials", type=int, default=TRIALS)
    commands.add_parser("status", help="show levels, references and baselines")
    args = parser.parse_args()
    if getattr(args, "trials", 1) < 1 or getattr(args, "trials", 1) > 10:
        parser.error("--trials must be between 1 and 10")
    return {"baseline": cmd_baseline, "run": cmd_run, "status": cmd_status}[args.command](args)


if __name__ == "__main__":
    sys.exit(main())
