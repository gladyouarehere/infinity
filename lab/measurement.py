"""Match champion and challenger in fresh sandboxes; keep grading and metrics outside."""
from concurrent.futures import ThreadPoolExecutor
from collections import Counter
import csv
from decimal import Decimal
from functools import partial
import io
import json
from math import isfinite
from pathlib import Path
import random
import secrets
import shutil
from statistics import median
import sys
import threading
import time
from tempfile import TemporaryDirectory

HERE = Path(__file__).resolve().parent
EVALUATION = HERE.parent / "evaluation"
if str(EVALUATION) not in sys.path:
    sys.path.insert(0, str(EVALUATION))

from bench_runner import atomic_write_json, build_agent_config
from curriculum import DEFAULT_PIN, LEVELS, tasks_of
from harness_compare import (DEFAULT_MAX_COST, MODEL, REASONING, TIMEOUT, observe_task, observe_turn,
                             read_output, seed as seed_task)
from tasks import TASKS

if __package__:
    from . import sandbox
else:
    import sandbox

LOG_GOAL = (
    "Read {input} and write {output} containing exactly these integer counts: "
    "lines_total, level_counts (INFO, WARN, ERROR), and error_users (only users with errors, counted by user)."
)
LEVEL_NAMES = ("INFO", "WARN", "ERROR")
PAIR_RETRIES = 3  # provider outages are usually brief; a lasting one still pauses grading
RETRY_SECONDS = 60
CODEX_MODEL = "gpt-6.2-sol"  # the fixed grading model of the Codex backend
CODEX_REASONING = "high"
OPENCODE_MODEL = "deepseek-v4.1-flash"  # the OpenCode Go subscription, through the host relay
OPENCODE_REASONING = "max"
CLAUDE_MODEL = "claude-haiku-5-5"
CLAUDE_REASONING = "low"


def grading_settings(backend):
    if backend == "claude":
        # The Claude subscription through the official Claude Code binary; cost is its API-price equivalent.
        return {"provider": "claude", "model": CLAUDE_MODEL, "reasoning": CLAUDE_REASONING,
                "efficiency_metric": "usd"}
    if backend == "codex":
        return {"provider": "codex", "model": CODEX_MODEL, "reasoning": CODEX_REASONING,
                "efficiency_metric": "total_tokens"}
    if backend == "opencode":
        # Cost is OpenCode's list price of the call; the subscription allowance pays, never a balance.
        return {"provider": "opencode", "model": OPENCODE_MODEL, "reasoning": OPENCODE_REASONING,
                "efficiency_metric": "usd"}
    if backend == "openrouter":
        return {"provider": "openrouter", "model": MODEL, "reasoning": REASONING,
                "pin": DEFAULT_PIN, "max_usd": DEFAULT_MAX_COST}
    raise ValueError(f"Unknown grading backend: {backend!r}")


class Incomparable(RuntimeError):
    """A trial without trusted metrics, such as a provider or relay failure before the deadline."""


def log_fixture(variant, rows=None):
    rng = random.Random(variant)
    levels, errors, lines = Counter(), Counter(), []
    for row in range(rng.randint(12, 35) if rows is None else rows):
        level = rng.choice(LEVEL_NAMES)
        user = rng.choice(("alice", "marco", "li", "amina", "noor"))
        minute, second = divmod(row, 60)
        lines.append(f"2026-11-19T14:{minute:02d}:{second:02d}Z {level} user={user} event=request")
        levels[level] += 1
        if level == "ERROR":
            errors[user] += 1
    return "\n".join(lines) + "\n", {
        "lines_total": len(lines), "level_counts": {level: levels[level] for level in LEVEL_NAMES},
        "error_users": dict(errors),
    }


def seed_growth_goal(workspace, generation):
    """Provide training input only: held-out variants and answers stay outside growth."""
    logs = workspace / "logs"
    logs.mkdir(exist_ok=True)
    (logs / "training.log").write_text(log_fixture(f"growth-{generation}")[0], encoding="utf-8")


def measurement_spec(levels, trials, *, csv_holdout=False, backend="openrouter"):
    """Canonical settings for identifying comparable lab scores."""
    names = [level["name"] for level in LEVELS]
    unknown = set(levels) - set(names)
    if unknown or trials < 1:
        raise ValueError(f"Invalid lab measurement settings: levels={levels!r}, trials={trials}")
    return {"protocol": "matched-sandbox-v2", "levels": [name for name in names if not levels or name in levels],
            "trials": trials, "timeout": TIMEOUT, **grading_settings(backend),
            **({"csv_holdout": True, "csv_format": "quoted-shuffled-v1"} if csv_holdout else {})}


def stage_spec(work, spec):
    """Write the declared input bytes. A generator can pass None to build a spec before choosing its paths."""
    if work is not None:
        for name, contents in spec["files"].items():
            path = work / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(contents.encode("utf-8"))
    return spec


def csv_fixture(work, variant):
    rng = random.Random(variant)
    relative = "data/sales.csv"
    columns = ["region", "product", "units", "price_cents"]
    rng.shuffle(columns)
    text = io.StringIO(newline="")
    writer = csv.DictWriter(text, columns, lineterminator="\r\n")
    writer.writeheader()
    totals = {}
    for row in range(rng.randint(12, 24)):
        region = "north, coast" if row == 0 else rng.choice(("north", "south", "east", "west"))
        units, price = rng.randint(1, 20), rng.randint(50, 2500)
        product = 'widget "large", pack' if row == 0 else rng.choice(("widget", "gadget"))
        writer.writerow(dict(region=region, product=product, units=units, price_cents=price))
        total = totals.setdefault(region, {"orders": 0, "units": 0, "revenue_cents": 0})
        total["orders"] += 1
        total["units"] += units
        total["revenue_cents"] += units * price
    data = text.getvalue()
    return stage_spec(work, {**TASKS["csv-totals"], "files": {relative: data}, "expected": {"totals.json": totals}})


def trial_trace(work):
    """Bounded candidate-reported evidence for diagnosis, never used to grade."""
    data = read_output(work, ".infinity/events", 1_048_576)
    if not data:
        return None
    models = 0
    tools = []
    for line in data.splitlines():
        try:
            event = json.loads(line)
        except (ValueError, RecursionError):
            continue
        if not isinstance(event, dict):
            continue
        kind = event.get("kind")
        if kind == "model":
            models += 1
        elif kind == "tool" and len(tools) < 32:
            attempt = event.get("attempt")
            status = event.get("status")
            tool = {"attempt": attempt[:512] if isinstance(attempt, str) else None,
                    "status": status if status in ("completed", "error") else None}
            result = event.get("result")
            if status == "error" and isinstance(result, dict) and isinstance(result.get("error"), str):
                tool["error"] = result["error"][:240]
            tools.append(tool)
    return {"model_calls": models, "tools": tools} if models or tools else None


def spec_turn(task, spec):
    """A generated task spec as a single-turn fixture for `compare_genomes`."""
    output, source = next(iter(spec["expected"])), next(iter(spec["files"]))
    return ("single", spec["prompt"], output, source), {"__task__": task, "spec": spec}


def suite_cases(levels, trials, csv_holdout=False):
    """The fixed curriculum levels, plus an optional fresh CSV holdout, as cases for `compare_genomes`."""
    names = measurement_spec(levels, trials, csv_holdout=csv_holdout)["levels"]
    tasks = [task for level in LEVELS if level["name"] in names for task in tasks_of(level)]
    if csv_holdout and "csv-totals" not in tasks:
        tasks.append("csv-totals")

    def stage(task):
        if task == "csv-totals" and csv_holdout:
            return lambda work, variant: spec_turn(task, csv_fixture(work, variant))
        return lambda work, variant: stage_fixture(work, task, variant)
    return [(task, trials, stage(task)) for task in tasks]


def stage_fixture(work, task, trial):
    if task == "reuse":
        relative, output = "logs/held-out.log", "held-out-stats.json"
        log, expected = log_fixture(trial)
        (work / "logs").mkdir()
        (work / relative).write_text(log, encoding="utf-8")
        return ("single", LOG_GOAL.format(input=relative, output=output), output, relative), {output: expected}
    turns, expected = seed_task(work, None, task)
    (turn,) = turns
    return turn, expected


def genome_files(genome):
    src = genome / "src"
    if src.is_symlink() or not src.is_dir():
        raise RuntimeError(f"No regular src tree in genome {genome.name}")
    files = {}
    for path in src.rglob("*"):
        if path.is_symlink() or not (path.is_dir() or path.is_file()):
            raise RuntimeError(f"Unsupported genome entry: {path.relative_to(genome)}")
        if path.is_file():
            files[path.relative_to(genome).as_posix()] = path.read_bytes()
    if "src/load.lisp" not in files:
        raise RuntimeError(f"Missing src/load.lisp in genome {genome.name}")
    return files


def valid_metric(value):
    return type(value) in (int, float) and isfinite(value) and value >= 0


def run_trial(genome, files, fixture, directory, turn, expected, *, key, memory, cpus, spec, login=None):
    directory.mkdir(parents=True, exist_ok=True)
    run_tests = partial(sandbox.run_check, memory=memory, cpus=cpus)
    with TemporaryDirectory(prefix="infinity-measure-") as temporary:
        root = Path(temporary)
        staged, work = root / "staged", root / "result"
        shutil.copytree(fixture, staged)
        shutil.copytree(genome / "src", staged / "src", symlinks=True)
        measured = sandbox.run_candidate(staged, work, EVALUATION / "bench-agent.lisp", key=key,
                                         provider=spec["provider"], model=spec["model"], pin=spec.get("pin"),
                                         effort=spec["reasoning"], memory=memory, cpus=cpus, timeout=spec["timeout"],
                                         login=login)
        timed_out = measured.get("timed_out", False)
        metric = spec.get("efficiency_metric", "usd")
        usage = measured.get(metric)
        usage_valid = type(usage) is int and usage >= 0 if metric == "total_tokens" else valid_metric(usage)
        metrics_valid = not measured["provider_error"] and valid_metric(measured["seconds"]) and (timed_out or usage_valid)
        grade = {"checks": {}}
        trace = trial_trace(work) if measured["ok"] else None
        if metrics_valid and measured["ok"] and not timed_out:
            if "__task__" in expected:
                task = expected["__task__"]
                spec = expected.get("spec") or TASKS[task]
                grade = observe_task(work, directory / turn[0], spec,
                                     run_tests=run_tests, inherited_files=files)
                if grade.get("wrong_outputs") and isinstance(spec.get("expected"), dict):
                    grade["differences"] = output_differences(work, {name: spec["expected"][name]
                                                                     for name in grade["wrong_outputs"]})
            else:
                grade = observe_turn(work, directory, turn, expected)
        outcome = {**grade, "ok": measured["ok"], "provider_error": measured["provider_error"],
                   "seconds": measured["seconds"] if valid_metric(measured["seconds"]) else None,
                   metric: usage if usage_valid else None,
                   "timed_out": timed_out,
                   "trace": trace,
                   "solved": bool(grade["checks"]) and all(grade["checks"].values())}
    atomic_write_json(directory / "outcome.json", outcome)
    if not metrics_valid:
        reason = "provider/relay failure" if measured["provider_error"] else "missing or invalid trusted metrics"
        raise Incomparable(f"Incomparable measurement ({reason}): {directory}")
    return outcome


def _same(actual, want):
    """The grader's exactness: JSON equality with types preserved."""
    return json.dumps(actual, sort_keys=True) == json.dumps(want, sort_keys=True)


def _wrong_paths(actual, want, prefix="", depth=0):
    """Key paths of ACTUAL that differ from WANT, two levels deep: names only, never values."""
    if not (isinstance(actual, dict) and isinstance(want, dict)) or depth >= 2:
        return [f"{prefix or 'the whole value'} differs"]
    paths = []
    for key in sorted(set(want) | set(actual), key=str):
        path = f"{prefix}.{key}" if prefix else str(key)
        if key not in actual:
            paths.append(f"{path} missing")
        elif key not in want:
            paths.append(f"{path} unexpected")
        elif not _same(actual[key], want[key]):
            paths.extend(_wrong_paths(actual[key], want[key], path, depth + 1))
    return paths or [f"{prefix or 'the whole value'} differs in types or number formats"]


def output_differences(work, expected):
    """For each wrong output file, where it differs from the expected result, without the expected values."""
    details = {}
    for relative, want in expected.items():
        data = read_output(work, relative, 131072)
        if data is None:
            details[relative] = "missing"
            continue
        if isinstance(want, str):
            if data.decode("utf-8", errors="replace").rstrip() != want.rstrip():
                details[relative] = "text differs"
            continue
        try:
            actual = json.loads(data)
        except (ValueError, RecursionError):
            details[relative] = "not valid JSON"
            continue
        if not _same(actual, want):
            paths = _wrong_paths(actual, want)
            details[relative] = "; ".join(paths[:6]) + (f"; {len(paths) - 6} more" if len(paths) > 6 else "")
    return details


def failure_note(outcome):
    """One factual line about an unsolved trial, for the next growth goal. Never contains expected outputs."""
    if outcome.get("timed_out"):
        note = "ran out of time"
    elif not outcome.get("ok"):
        note = "ended without a usable result"
    else:
        differences = outcome.get("differences") or {}
        parts = ([f"{name}: {detail}" for name, detail in differences.items()] if differences
                 else [f"wrong or missing {', '.join(outcome['wrong_outputs'])}"] if outcome.get("wrong_outputs") else [])
        if outcome.get("unexpected_changes"):
            parts.append("also changed " + ", ".join(outcome["unexpected_changes"][:4]))
        note = "; ".join(parts) or "failed the check"
    errors = [tool["error"][:160] for tool in ((outcome.get("trace") or {}).get("tools") or []) if tool.get("error")]
    return note + (f" (tool errors: {' | '.join(errors[:2])})" if errors else "")


def score(tasks, metric="usd"):
    summary = {}
    for task, outcomes in tasks.items():
        ran = [trial for trial in outcomes if not trial.get("skipped")]
        solved = [trial for trial in ran if trial["solved"]]
        summary[task] = {"solved": len(solved), "trials": len(ran),
                         metric: median(trial[metric] for trial in solved) if solved else None,
                         "seconds": median(trial["seconds"] for trial in solved) if solved else None,
                         "failures": [failure_note(trial) for trial in ran if not trial["solved"]]}
        if len(ran) < len(outcomes):
            summary[task]["skipped"] = len(outcomes) - len(ran)
    trials = sum(task["trials"] for task in summary.values())
    solved = sum(task["solved"] for task in summary.values())
    return {"solved": solved, "trials": trials, "solve_rate": solved / trials if trials else 0.0,
            metric: round(sum(task[metric] or 0 for task in summary.values()), 6),
            "seconds": round(sum(task["seconds"] or 0 for task in summary.values()), 1), "tasks": summary}


def meets(summary, required):
    """Whether a single body's score reaches every task's required number of solved trials."""
    return all(summary["tasks"][task]["solved"] >= need for task, need in required.items())


def compare_genomes(incumbent, candidate: Path, output: Path, *, key: str | None = None, cases, spec: dict, memory: str,
                    cpus: float, variants=None, resume=False, parallel=1, required=None,
                    login=None) -> tuple[dict | None, dict]:
    """Return (champion score, challenger score), or reject the match as incomparable.

    CASES are (task, trials, stage) with stage(work, variant) -> (turn, expected). With INCUMBENT None only the
    candidate is graded and the champion score is None. Up to PARALLEL pairs run at once; inside a pair both
    bodies get the same fixture one after the other, alternating which goes first.

    REQUIRED, for a single body only, maps tasks to the solved trials it needs. A trial is skipped once it cannot
    change that verdict: some task can no longer reach its number, or its own task already has."""
    if required and incumbent:
        raise ValueError("required solves apply to grading a single body")
    genomes = {role: path for role, path in (("incumbent", incumbent), ("candidate", candidate)) if path}
    files = {role: genome_files(genome) for role, genome in genomes.items()}
    results = {role: {task: [None] * count for task, count, _ in cases} for role in genomes}
    agent = {name: spec[name] for name in ("provider", "model", "reasoning")}
    if agent["provider"] == "opencode":
        agent["provider"] = "openrouter"  # the body's transport; the relay sends it to OpenCode Go
    if spec["provider"] == "openrouter":
        agent["routing"] = {"only": [spec["pin"]], "allow_fallbacks": False}
    config = build_agent_config({"orchestrator": agent}, max_usd=spec.get("max_usd", 0.0))
    config["trace_tool_arguments"] = True
    run_trial_with_limits = partial(run_trial, key=key, memory=memory, cpus=cpus, spec=spec, login=login)
    if variants is None:
        variants = [secrets.randbits(64) for _ in range(max(count for _, count, _ in cases))]
    settings = {**spec, "memory": memory, "cpus": cpus, "variants": list(variants),
                "cases": [[task, count] for task, count, _ in cases],
                "genomes": {role: path.name for role, path in genomes.items()},
                **({"required": required} if required else {})}
    required = required or {}
    output.mkdir(parents=True, exist_ok=resume)
    settings_path = output / "settings.json"
    if settings_path.exists():
        if json.loads(settings_path.read_text(encoding="utf-8")) != settings:
            raise ValueError(f"grading settings changed: {output}")
    else:
        atomic_write_json(settings_path, settings)
    counts = {task: count for task, count, _ in cases}
    tally_lock = threading.Condition()
    solved, failed, finished = Counter(), Counter(), Counter()
    hopeless = threading.Event()

    def tally(task, outcome):
        with tally_lock:
            if outcome["solved"]:
                solved[task] += 1
            elif task in required:
                failed[task] += 1
                if failed[task] > counts[task] - required[task]:
                    hopeless.set()

    def decided(task):
        with tally_lock:
            return hopeless.is_set() or solved[task] >= required.get(task, counts[task] + 1)

    def spare(task, trial):
        return trial > 0 and required.get(task, counts[task]) < counts[task]

    def done(task):
        with tally_lock:
            finished[task] += 1
            tally_lock.notify_all()

    def run_pair(index, task, trial, stage):
        try:
            attempt_pair(index, task, trial, stage)
        finally:
            done(task)

    def attempt_pair(index, task, trial, stage):
        directory = output / task / f"trial-{trial + 1:02d}"
        order = tuple(genomes) if index % 2 == 0 else tuple(reversed(genomes))
        plan = {"order": list(order), "variant": variants[trial]}
        pair = directory / "pair.json"
        attempt = directory
        if pair.exists():
            saved = json.loads(pair.read_text(encoding="utf-8"))
            previous = saved.pop("complete", None)
            if saved != plan:
                raise ValueError(f"grading fixture changed: {directory}")
            if previous is not None:
                for role in order:
                    result = directory / previous / role / "outcome.json"
                    results[role][task][trial] = json.loads(result.read_text(encoding="utf-8"))
                if required:
                    tally(task, results["candidate"][task][trial])
                return
            attempt = directory / f"retry-{time.time_ns()}"
        if required and spare(task, trial):
            with tally_lock:  # a spare input runs only once the earlier ones of its task have failed
                tally_lock.wait_for(lambda: finished[task] >= trial or hopeless.is_set())
        if required and decided(task):
            results["candidate"][task][trial] = {"solved": False, "skipped": True}
            return
        atomic_write_json(pair, plan)
        for retry in range(PAIR_RETRIES + 1):
            try:
                with TemporaryDirectory(prefix="infinity-fixture-") as temporary:
                    fixture = Path(temporary)
                    turn, expected = stage(fixture, variants[trial])
                    hidden = fixture / ".infinity"
                    hidden.mkdir()
                    (hidden / "prompt").write_text(turn[1], encoding="utf-8")
                    atomic_write_json(hidden / "agent-config.json", config)
                    for role in order:
                        results[role][task][trial] = run_trial_with_limits(genomes[role], files[role], fixture,
                                                                           attempt / role, turn, expected)
                break
            except Incomparable:
                if retry == PAIR_RETRIES:
                    raise
                time.sleep(RETRY_SECONDS * (retry + 1))
                attempt = directory / f"retry-{time.time_ns()}"  # both sides again on the same input
        atomic_write_json(pair, {**plan, "complete": attempt.relative_to(directory).as_posix()})
        if required:
            tally(task, results["candidate"][task][trial])

    # Spare trials of a task that needs fewer solves than it has trials queue last and wait for their task's
    # earlier trials. With required solves, the first input of the first task runs alone: when every input of that
    # task must pass, its failure decides the check before anything else starts.
    jobs = sorted(((task, trial, stage) for task, count, stage in cases for trial in range(count)),
                  key=lambda job: spare(job[0], job[1]))
    if required and jobs and required.get(jobs[0][0]) == counts[jobs[0][0]]:
        run_pair(0, *jobs[0])
        jobs = jobs[1:]
    indexed = [(index + 1 if required else index, *job) for index, job in enumerate(jobs)]
    if not required and parallel > 1:
        indexed.reverse()  # harder tasks sit last in tracks and holdouts; starting them first shrinks the parallel tail
    pool = ThreadPoolExecutor(max_workers=parallel)
    futures = [pool.submit(run_pair, *job) for job in indexed]
    try:
        for future in futures:
            future.result()
    finally:
        # Unstarted pairs are dropped; finished ones stay on disk for a resumed run.
        pool.shutdown(wait=True, cancel_futures=True)
    metric = spec.get("efficiency_metric", "usd")
    summary = {role: score(scores, metric) for role, scores in results.items()}
    if "incumbent" in summary:
        # Compare efficiency on inputs both bodies solved. A median can still move on one outlier,
        # so check for repeated gains within individual pairs too.
        repeated = {metric: False, "seconds": False}
        matched = {role: {task: [] for task, _, _ in cases} for role in genomes}
        max_slowdown = spec.get("max_slowdown_percent")
        latency_pairs = {}
        for task, count, _ in cases:
            usage_wins = time_wins = slower = 0
            for left, right in zip(results["incumbent"][task], results["candidate"][task]):
                if left["solved"] and right["solved"]:
                    matched["incumbent"][task].append(left)
                    matched["candidate"][task].append(right)
                    usage_wins += 0 < left[metric] and right[metric] <= .9 * left[metric]
                    time_wins += (0 < left["seconds"] and right["seconds"] <= .9 * left["seconds"]
                                  and right[metric] <= left[metric])
                    if max_slowdown is not None:
                        slower += (100 * Decimal(str(right["seconds"])) >
                                   (100 + max_slowdown) * Decimal(str(left["seconds"])))
            if max_slowdown is not None:
                latency_pairs[task] = {"both_solved": len(matched["candidate"][task]), "slower": slower}
            repeated[metric] |= usage_wins >= max(2, count // 2 + 1)
            repeated["seconds"] |= time_wins >= max(2, count // 2 + 1)
        summary["candidate"]["repeatable"] = repeated
        if latency_pairs:
            summary["candidate"]["latency_pairs"] = latency_pairs
        for role, trials in matched.items():
            paired = score(trials, metric)
            summary[role]["paired"] = {key: paired[key] for key in ("trials", metric, "seconds")}
    atomic_write_json(output / "summary.json", summary)
    return summary.get("incumbent"), summary["candidate"]
