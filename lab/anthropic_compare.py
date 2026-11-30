#!/usr/bin/env python3
"""Measure OMP and a trusted Infinity seed on three fresh log-statistics fixtures."""
import argparse
import json
import os
from pathlib import Path
import secrets
import shutil
import subprocess
import tarfile
from tempfile import TemporaryDirectory, mkdtemp
import time

if __package__:
    from .measurement import LOG_GOAL, log_fixture
    from .genome import copy_genome
else:
    from measurement import LOG_GOAL, log_fixture
    from genome import copy_genome

from bench_runner import ROOT, atomic_write_json
from harness_compare import (call_log, invoke_infinity, invoke_omp, number, observe_turn,
                             omp_messages, read_events, summarize, turn_completed)

MODEL = "claude-haiku-5-5"
EFFORT = "low"
SIZES = (148, 158, 168)
TIMEOUT = 90
MAX_USD = .05  # API-price equivalent; not subscription billing.


def cli_json(args, *, env=None):
    result = subprocess.run(args, env=env, capture_output=True, check=True, timeout=10)
    return json.loads(result.stdout)


def subscription_envs(root):
    base = {"HOME": str(Path.home()), "PATH": os.environ["PATH"], "LANG": "C.UTF-8",
            "DISABLE_AUTOUPDATER": "1"}
    status = cli_json(["claude", "auth", "status", "--json"], env=base)
    if not status.get("loggedIn") or (status.get("authMethod"), status.get("apiProvider")) != (
            "claude.ai", "firstParty"):
        raise RuntimeError("Claude Code is not using a first-party claude.ai subscription")
    credentials = cli_json(["omp", "auth", "export"])["credentials"]
    tokens = [cred["access"] for item in credentials if item.get("provider") == "anthropic"
              and (cred := item["credential"]).get("type") == "oauth"
              and cred.get("access") and cred.get("expires", 0) > time.time() * 1000]
    if len(tokens) != 1:
        raise RuntimeError("OMP needs one current Anthropic OAuth login; no key or refresh token is used")
    home = root / "omp-home"
    home.mkdir()
    wrapper = root / "bin" / "claude"
    wrapper.parent.mkdir()
    shutil.copyfile(Path(__file__).with_name("observe-claude.py"), wrapper)
    wrapper.chmod(0o700)
    return ({**base, "HOME": str(home), "ANTHROPIC_OAUTH_TOKEN": tokens[0]},
            {**base, "PATH": f"{wrapper.parent}:{base['PATH']}",
             "BENCH_CLAUDE_BIN": shutil.which("claude", path=base["PATH"]), "BENCH_CLAUDE_MODEL": MODEL,
             "INFINITY_TURN_USD": str(MAX_USD)})


def seed_source(root, revision):
    commit = subprocess.check_output(["git", "rev-parse", "--verify", "--end-of-options", f"{revision}^{{commit}}"],
                                     cwd=ROOT, text=True, timeout=10).strip()
    archive = root / "src.tar"
    with archive.open("wb") as output:
        subprocess.run(["git", "archive", commit, "src"], cwd=ROOT, stdout=output, check=True, timeout=10)
    with tarfile.open(archive) as bundle:
        bundle.extractall(root, filter="data")
    return commit, copy_genome(root / "src")


def trial_report(events, process, *, omp, claude=()):
    models = omp_messages(events) if omp else [e for e in events if e.get("kind") == "model"]
    results = [e for e in claude if e["kind"] == "result"]
    if omp:
        routed = bool(models) and all((m.get("provider"), m.get("model")) == ("anthropic", MODEL) for m in models)
        stats = summarize(events, True)
        starts = {e.get("toolCallId"): e.get("at_ms") for e in events if e.get("type") == "tool_execution_start"}
        tool_ms = []
        for event in events:
            if event.get("type") == "tool_execution_end":
                start, end = starts.get(event.get("toolCallId")), event.get("at_ms")
                tool_ms.append(round(end - start, 3) if start is not None and end is not None else None)
    else:
        inits = [e for e in claude if e["kind"] == "init"]
        replies = [e for e in claude if e["kind"] == "assistant"]
        routed = (bool(inits and replies and results and models)
                  and all(e.get("key_source") in ("none", "oauth") for e in inits)
                  and all(e.get("model") == MODEL for e in inits + replies)
                  and all((m.get("provider"), m.get("model"), (m.get("reasoning") or {}).get("effort")) ==
                          ("claude", MODEL, EFFORT) for m in models))
        stats = summarize([e for e in events if e.get("kind") != "model"] + [
            {"kind": "model", "usage": r.get("usage")} for r in results], False)
        model_ids = {e["id"] for e in replies if e.get("id")}
        stats["model_calls"] = len(model_ids) or None
        tool_ms = [number(e.get("ms")) for e in events if e.get("kind") == "tool"]
    outcome = (events[-1].get("event") or {}) if events and not omp else {}
    complete = process.get("exit") == 0 and turn_completed(events, omp)
    error = (process.get("error") or outcome.get("error") or
             next((m["error"] for m in models if m.get("error")), None))
    if not routed and not error:
        error = "Could not verify the requested model and subscription route"
    if not error and (not complete or any(not e["ok"] for e in results)):
        error = "Turn did not complete successfully"
    return {**stats, "verified_route": routed, "completed": complete, "error": error,
            "seconds": round(process["seconds"], 3), "startup_seconds": process.get("startup_seconds"),
            "harness_model_calls": len(models), "harness_model_ms": [number(m.get("duration" if omp else "ms")) for m in models],
            "tool_ms": tool_ms,
            "claude_result_ms": [e.get("ms") for e in results], "claude_api_ms": [e.get("api_ms") for e in results],
            "tool_log": call_log(events, omp)}


def match(seed, output, omp_env, claude_env, report):
    relative, deliverable = "logs/app.log", "stats.json"
    turn = ("single", LOG_GOAL.format(input=relative, output=deliverable), deliverable, relative)
    for index, lines in enumerate(SIZES, 1):
        variant = secrets.randbits(64)
        log, expected = log_fixture(variant, lines)
        order = ("omp", "infinity") if index % 2 else ("infinity", "omp")
        pair = {"trial": index, "lines": lines, "variant": variant, "order": order, "runs": {}}
        report["pairs"].append(pair)
        for harness in order:
            directory = output / f"trial-{index}" / harness
            directory.mkdir(parents=True)
            with TemporaryDirectory(prefix=f"anthropic-{harness}-") as temporary:
                work = Path(temporary)
                (work / "logs").mkdir()
                (work / relative).write_text(log, encoding="utf-8")
                if harness == "omp":
                    groups, process = invoke_omp(work, directory, [turn], TIMEOUT, lambda *_: True,
                                                 provider="anthropic", model=MODEL, reasoning=EFFORT,
                                                 env=omp_env, max_cost=MAX_USD)
                    row = trial_report(groups[0] if groups else [], process, omp=True)
                else:
                    copy_genome(seed, work / "src")
                    trace = directory / "claude.jsonl"
                    groups, process = invoke_infinity(work, directory, [turn], TIMEOUT, lambda *_: True,
                                                      provider="claude", model=MODEL, reasoning=EFFORT,
                                                      env={**claude_env, "BENCH_CLAUDE_TRACE": str(trace)}, max_cost=MAX_USD)
                    row = trial_report(groups[0] if groups else [], process, omp=False, claude=read_events(trace))
                row["checks"] = observe_turn(work, directory, turn, {deliverable: expected})["checks"]
                row["solved"] = not row["error"] and all(row["checks"].values())
            pair["runs"][harness] = row
            atomic_write_json(output / "summary.json", report)
            print(f"{index} {lines} lines {harness}: {row['seconds']:.3f}s, "
                  f"{row['error'] or ('correct' if row['solved'] else 'incorrect')}", flush=True)
            if row["error"]:
                raise RuntimeError(f"{harness} measurement stopped: {row['error']}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("revision", help="trusted Git revision; never use this host runner for grown source")
    args = parser.parse_args()
    base = ROOT / ".evaluations"
    base.mkdir(exist_ok=True)
    output = Path(mkdtemp(prefix="haiku-paired-", dir=base))
    print(f"Report: {output / 'summary.json'}", flush=True)
    report = {"model": MODEL, "requested_effort": EFFORT, "timeout_seconds": TIMEOUT, "pairs": [],
              "metric": "cold process launch to exit", "usage_cost_basis": "API-price equivalent, not billed USD",
              "complete": False}
    try:
        with TemporaryDirectory(prefix="anthropic-seed-") as temporary:
            root = Path(temporary)
            report["revision"], report["seed_digest"] = seed_source(root, args.revision)
            omp_env, claude_env = subscription_envs(root)
            report["versions"] = {cli: subprocess.check_output([cli, "--version"], text=True, timeout=10).strip()
                                  for cli in ("omp", "claude", "sbcl")}
            match(root / "src", output, omp_env, claude_env, report)
            report["complete"] = True
    except (OSError, RuntimeError, ValueError, subprocess.SubprocessError) as exc:
        report["error"] = str(exc)
        print(f"Stopped: {exc}", flush=True)
    finally:
        atomic_write_json(output / "summary.json", report)
    return int(not report["complete"] or not all(row["solved"] for pair in report["pairs"] for row in pair["runs"].values()))


if __name__ == "__main__":
    raise SystemExit(main())
