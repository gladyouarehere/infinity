"""Match champion and challenger in fresh sandboxes; keep grading and metrics outside."""
from collections import Counter
from functools import partial
from math import isfinite
from pathlib import Path
import random
import secrets
import shutil
from statistics import median
import sys
from tempfile import TemporaryDirectory

HERE = Path(__file__).resolve().parent
EVALUATION = HERE.parent / "evaluation"
if str(EVALUATION) not in sys.path:
    sys.path.insert(0, str(EVALUATION))

from bench_runner import atomic_write_json, build_agent_config
from curriculum import DEFAULT_PIN, LEVELS, tasks_of
from harness_compare import DEFAULT_MAX_COST, MODEL, REASONING, TIMEOUT, observe_task, observe_turn, seed as seed_task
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


def measurement_spec(levels, trials):
    """Canonical settings for identifying comparable lab scores."""
    names = [level["name"] for level in LEVELS]
    unknown = set(levels) - set(names)
    if unknown or trials < 1:
        raise ValueError(f"Invalid lab measurement settings: levels={levels!r}, trials={trials}")
    return {"protocol": "matched-sandbox-v2", "levels": [name for name in names if not levels or name in levels],
            "trials": trials, "provider": "openrouter", "model": MODEL, "reasoning": REASONING,
            "pin": DEFAULT_PIN, "timeout": TIMEOUT, "max_usd": DEFAULT_MAX_COST}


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


def run_trial(genome, files, fixture, directory, turn, expected, *, key, memory, cpus):
    directory.mkdir(parents=True, exist_ok=True)
    run_tests = partial(sandbox.run_check, memory=memory, cpus=cpus)
    with TemporaryDirectory(prefix="infinity-measure-") as temporary:
        root = Path(temporary)
        staged, work = root / "staged", root / "result"
        shutil.copytree(fixture, staged)
        shutil.copytree(genome / "src", staged / "src", symlinks=True)
        measured = sandbox.run_candidate(staged, work, EVALUATION / "bench-agent.lisp", key=key,
                                         model=MODEL, pin=DEFAULT_PIN, memory=memory, cpus=cpus, timeout=TIMEOUT)
        metrics_valid = not measured["provider_error"] and all(
            valid_metric(measured[name]) for name in ("seconds", "usd")
        )
        grade = {"checks": {}}
        if metrics_valid and measured["ok"]:
            if "__task__" in expected:
                grade = observe_task(work, directory / turn[0], TASKS[expected["__task__"]],
                                     run_tests=run_tests, inherited_files=files)
            else:
                grade = observe_turn(work, directory, turn, expected)
        outcome = {**grade, "ok": measured["ok"], "provider_error": measured["provider_error"],
                   "seconds": measured["seconds"] if valid_metric(measured["seconds"]) else None,
                   "usd": measured["usd"] if valid_metric(measured["usd"]) else None,
                   "solved": bool(grade["checks"]) and all(grade["checks"].values())}
    atomic_write_json(directory / "outcome.json", outcome)
    if not metrics_valid:
        reason = "provider/relay failure" if measured["provider_error"] else "missing or invalid trusted metrics"
        raise RuntimeError(f"Incomparable measurement ({reason}): {'/'.join(directory.parts[-3:])}")
    return outcome


def score(tasks):
    summary = {}
    for task, outcomes in tasks.items():
        solved = [trial for trial in outcomes if trial["solved"]]
        summary[task] = {"solved": len(solved), "trials": len(outcomes),
                         "usd": median(trial["usd"] for trial in solved) if solved else None,
                         "seconds": median(trial["seconds"] for trial in solved) if solved else None}
    trials = sum(task["trials"] for task in summary.values())
    solved = sum(task["solved"] for task in summary.values())
    return {"solved": solved, "trials": trials, "solve_rate": solved / trials,
            "usd": round(sum(task["usd"] or 0 for task in summary.values()), 6),
            "seconds": round(sum(task["seconds"] or 0 for task in summary.values()), 1), "tasks": summary}


def compare_genomes(incumbent: Path, candidate: Path, output: Path, *, key: str, levels: list[str],
                    trials: int, memory: str, cpus: float, variants=None) -> tuple[dict, dict]:
    """Return (champion score, challenger score), or reject the match as incomparable."""
    spec = measurement_spec(levels, trials)
    tasks = [task for level in LEVELS if level["name"] in spec["levels"] for task in tasks_of(level)]
    genomes = {"incumbent": incumbent, "candidate": candidate}
    files = {role: genome_files(genome) for role, genome in genomes.items()}
    results = {role: {task: [] for task in tasks} for role in genomes}
    config = build_agent_config({"orchestrator": {
        "provider": "openrouter", "model": MODEL, "reasoning": REASONING,
        "routing": {"only": [DEFAULT_PIN], "allow_fallbacks": False},
    }}, max_usd=DEFAULT_MAX_COST)
    run_trial_with_limits = partial(run_trial, key=key, memory=memory, cpus=cpus)
    output.mkdir(parents=True, exist_ok=False)
    atomic_write_json(output / "settings.json", {**spec, "memory": memory, "cpus": cpus,
                                                "genomes": {role: path.name for role, path in genomes.items()}})
    for task_index, task in enumerate(tasks):
        for trial in range(trials):
            directory = output / task / f"trial-{trial + 1:02d}"
            with TemporaryDirectory(prefix="infinity-fixture-") as temporary:
                fixture = Path(temporary)
                variant = None
                if task == "reuse":
                    variant = secrets.randbits(64) if variants is None else variants[trial]
                turn, expected = stage_fixture(fixture, task, variant)
                hidden = fixture / ".infinity"
                hidden.mkdir()
                (hidden / "prompt").write_text(turn[1], encoding="utf-8")
                atomic_write_json(hidden / "agent-config.json", config)
                order = tuple(genomes) if (task_index * trials + trial) % 2 == 0 else tuple(reversed(genomes))
                atomic_write_json(directory / "pair.json", {"order": list(order), "variant": variant})
                for role in order:
                    outcome = run_trial_with_limits(genomes[role], files[role], fixture, directory / role, turn, expected)
                    results[role][task].append(outcome)
    summary = {role: score(scores) for role, scores in results.items()}
    atomic_write_json(output / "summary.json", summary)
    return summary["incumbent"], summary["candidate"]
