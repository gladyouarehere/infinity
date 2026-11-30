#!/usr/bin/env python3
"""Compare installed Oh My Pi and local Infinity on matched workloads."""
import argparse
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
import os
from pathlib import Path
import re
import selectors
import shutil
import signal
import statistics
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.parse
import urllib.request

from bench_runner import BUDGET_STOP_ERRORS, HERE, ROOT, atomic_write_json, build_agent_config, run_child
from lisp_first_eval import BENCHMARK_CASES, _setup_log_stats_goal_only_turn2, load_openrouter_key
from tasks import TASKS

MODEL = "deepseek/deepseek-v4.1-flash-1017"
REASONING = "max"
DEFAULT_MAX_COST = 0.05
OMP_MAX_COST = DEFAULT_MAX_COST
TIMEOUT = 120
MAX_TIMEOUT = 300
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

APP_LOG_LINES = (
    "2026-11-29T01:00:01Z INFO auth 42",
    "2026-11-29T01:00:02Z ERROR auth 185",
    "2026-11-29T01:00:03Z INFO billing 310",
    "2026-11-29T01:00:04Z WARN billing 95",
    "2026-11-29T01:00:05Z ERROR billing 420",
    "2026-11-29T01:00:06Z INFO auth 60",
    "2026-11-29T01:00:07Z ERROR search 250",
)
APP_LOG_EXPECTED = {
    "auth": {"requests": 3, "errors": 1, "max_latency_ms": 185},
    "billing": {"requests": 3, "errors": 1, "max_latency_ms": 420},
    "search": {"requests": 1, "errors": 1, "max_latency_ms": 250},
}


def reuse_turn(name, input_path):
    output = f"{name}-stats.json"
    return name, REUSE_PROMPT.format(input=input_path, output=output), output, input_path


def normalize_provider_slug(name):
    if not isinstance(name, str) or not name.strip():
        return ""
    return re.sub(r"[^a-z0-9]+", "", name.lower())


def emit_progress(enabled, message):
    if enabled:
        print(message, file=sys.stderr, flush=True)


def seed(work, source, workload):
    """Seed ONLY task fixtures into WORK (never Infinity's src/ for unrelated harnesses)."""
    del source  # Infinity's src/ is staged per-harness only when needed (reuse).
    if workload in TASKS:
        spec = TASKS[workload]
        for relative, text in spec["files"].items():
            (work / relative).parent.mkdir(parents=True, exist_ok=True)
            (work / relative).write_text(text, encoding="utf-8")
        output = as_list(spec["edit"])[0] if "edit" in spec else next(iter(spec["expected"]))
        return [("single", spec["prompt"], output, None)], {"__task__": workload}
    logs = work / "logs"
    logs.mkdir(parents=True, exist_ok=True)
    (logs / "app.log").write_text("\n".join(APP_LOG_LINES) + "\n", encoding="utf-8")
    expected = {"stats.json": APP_LOG_EXPECTED}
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


def prepare_harness_work(staging, work, harness, source, workload):
    shutil.copytree(staging, work)
    # Infinity's reuse workload needs its full source tree, including inherited extensions.
    # OMP never receives Infinity's source files as distractors.
    if harness == "infinity" and workload == "reuse":
        shutil.copytree(source / "src", work / "src", symlinks=True)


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


def unexpected_changes(work, files, allowed):
    """Workspace paths outside ALLOWED that were created, modified, replaced by symlinks or deleted."""
    seen, changed = set(), []
    for item in work.rglob("*"):
        path = item.relative_to(work)
        relative = path.as_posix()
        if relative not in files and any(part in (".infinity", "__pycache__") for part in path.parts):
            continue
        if not (item.is_file() or item.is_symlink()):
            continue
        seen.add(relative)
        if relative not in allowed and (relative not in files or item.is_symlink()
                                        or item.read_bytes() != files[relative]):
            changed.append(relative)
    changed += [relative for relative in files if relative not in seen and relative not in allowed]
    return sorted(changed)


def run_python(work, args):
    """True when a Python child in WORK exits 0 within 15 seconds."""
    try:
        code, _, _ = run_child([sys.executable, "-B", *args], cwd=work, timeout=15)
    except (TimeoutError, OSError):
        return False
    return code == 0


def output_matches(work, relative, want):
    """Exact text up to trailing whitespace, or JSON equal to WANT with types preserved."""
    data = read_output(work, relative, 65536)
    if data is None:
        return False
    if isinstance(want, str):
        return data.decode("utf-8", errors="replace").rstrip() == want.rstrip()
    try:
        actual = json.loads(data, object_pairs_hook=no_duplicate_keys)
    except (ValueError, RecursionError):
        return False
    return json.dumps(actual, sort_keys=True) == json.dumps(want, sort_keys=True)


def as_list(value):
    return [value] if isinstance(value, str) else list(value)


def observe_task(work, path, spec, *, run_tests=run_python, inherited_files=None):
    """Grade a single-turn task from tasks.py and keep its outputs beside the trace."""
    path.mkdir(exist_ok=True)
    files = spec["files"]
    edits = as_list(spec["edit"]) if "edit" in spec else []
    outputs = edits or list(spec["expected"])
    for relative in outputs:
        data = read_output(work, relative, 131072)
        if data is not None:
            (path / relative.replace("/", "__")).write_bytes(data)
    initial = {**(inherited_files or {}), **{name: text.encode("utf-8") for name, text in files.items()}}
    stray = unexpected_changes(work, initial, set(outputs))
    wrong = []
    if edits:
        tests = as_list(spec["tests"])
        tests_unchanged = all(read_output(work, t, 131072) == files[t].encode("utf-8") for t in tests)
        runnable = tests_unchanged and all(read_output(work, e, 131072) is not None for e in edits)
        checks = {
            "tests_unchanged": tests_unchanged,
            "existing_tests_pass": runnable and run_tests(work, ["-m", "unittest", *tests]),
            "hidden_tests_pass": runnable and run_tests(work, ["-c", spec["hidden"]]),
            "only_expected_changes": not stray,
        }
    else:
        wrong = [relative for relative, want in spec["expected"].items()
                 if not output_matches(work, relative, want)]
        checks = {"expected_files_exact": not wrong, "only_expected_changes": not stray}
    return {"checks": checks, "artifact_before": None, "artifact_after": {},
            "wrong_outputs": wrong, "unexpected_changes": stray}


def observe_turn(work, directory, turn, expected, before=None):
    if "__task__" in expected:
        return observe_task(work, directory / turn[0], TASKS[expected["__task__"]])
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
                  and e.get("error") not in BUDGET_STOP_ERRORS]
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
    observed_usd = sum(report["usd"] for report in fields if report["usd"] is not None)
    return {
        "model_calls": len(models), "tool_calls": len(tools), "tool_errors": tool_errors,
        "tool_results": len(ended), "usage_reports": len(reports), "metric_reports": coverage,
        "observed_usd": round(observed_usd, 8) if any(r["usd"] is not None for r in fields) else None,
        **metrics,
    }


def call_log(events, omp):
    """One short line per tool call (tool, op, status, error excerpt) to show where rounds went."""
    lines = []
    if omp:
        names = {}
        for event in events:
            if event.get("type") == "tool_execution_start":
                names[event.get("toolCallId")] = event.get("toolName")
            elif event.get("type") == "tool_execution_end":
                name = event.get("toolName") or names.get(event.get("toolCallId")) or "tool"
                line = f"{name} {'error' if event.get('isError') else 'ok'}"
                if event.get("isError"):
                    line += " " + json.dumps(event.get("result"))[:160]
                lines.append(line)
        return lines
    for event in events:
        if event.get("kind") != "tool":
            continue
        name, _, tail = (event.get("attempt") or "").partition("]]")
        try:
            args = json.loads(tail)
        except ValueError:
            args = {}
        if not isinstance(args, dict):
            args = {}
        op = args.get("op") or ("write" if "content" in args else "")
        ok = event.get("status") == "completed"
        line = f"{name.lstrip('[')}{':' + op if op else ''} {'ok' if ok else event.get('status')}"
        if not ok:
            result = event.get("result")
            detail = result.get("error") if isinstance(result, dict) and result.get("error") else result
            line += " " + str(detail)[:160]
        lines.append(line)
    return lines


# OpenRouter generation stats can lag the response by many seconds; pending IDs retry together.
GENERATION_RETRY_DELAYS = (2.0, 4.0, 8.0, 16.0)


def lookup_generation(gen_id, api_key):
    """Return (upstream provider, None) for one OpenRouter generation, or (None, error)."""
    url = "https://openrouter.ai/api/v1/generation?" + urllib.parse.urlencode({"id": gen_id})
    req = urllib.request.Request(url, headers={"Authorization": f"Bearer {api_key}"})
    try:
        with urllib.request.urlopen(req, timeout=15) as resp:
            body = json.loads(resp.read().decode("utf-8", errors="replace"))
    except urllib.error.HTTPError as exc:
        return None, f"HTTP {exc.code}"
    except (urllib.error.URLError, TimeoutError, ValueError, OSError) as exc:
        return None, f"{type(exc).__name__}: {exc}"
    data = body.get("data") if isinstance(body, dict) else None
    name = data.get("provider_name") if isinstance(data, dict) else None
    if not (isinstance(name, str) and name) and isinstance(data, dict):
        responses = data.get("provider_responses")
        if isinstance(responses, list) and responses and isinstance(responses[-1], dict):
            name = responses[-1].get("provider_name")
    return (name, None) if isinstance(name, str) and name else (None, "generation has no provider_name")


def resolve_generations(ids, lookup, cache, delays=GENERATION_RETRY_DELAYS):
    """Map generation IDs to (upstream, error), retrying the unresolved ones while stats lag."""
    errors = {}
    pending = [gid for gid in dict.fromkeys(ids) if gid not in cache]
    for delay in (0.0, *delays):
        if not pending:
            break
        time.sleep(delay)
        failed = []
        for gid in pending:
            name, errors[gid] = lookup(gid)
            if name:
                cache[gid] = name
            else:
                failed.append(gid)
        pending = failed
    return {gid: (cache.get(gid), None if gid in cache else errors.get(gid)) for gid in ids}


def verify_upstreams(events, omp, pin_provider=None, lookup=None, generation_cache=None,
                     process_state=None, delays=GENERATION_RETRY_DELAYS):
    """Observe each call's OpenRouter upstream and check the requested pin.

    Infinity's stream reports the upstream; OMP's trace does not, so its calls are looked up by
    generation ID. routing_verified is True when every call is confirmed on the pinned upstream,
    False when a request or an observed upstream contradicts the pin, and None when some upstream
    could not be observed. An unobservable call never counts as a wrong one.
    """
    request_ok = True
    api_chat = True
    if omp:
        models = omp_messages(events)
        reported = [None] * len(models)
        ids = [m.get("responseId") for m in models]
        api_chat = not any(isinstance(m.get("providerPayload"), dict)
                           and m["providerPayload"].get("type") == "openaiResponsesHistory" for m in models)
        if pin_provider:
            state = process_state or {}
            request_ok = (state.get("openrouter_routing") == {"only": [pin_provider]}
                          and state.get("openrouter_api") == "chat-completions" and api_chat)
    else:
        models = [e for e in events if e.get("kind") == "model" and e.get("error") not in BUDGET_STOP_ERRORS]
        reported = [e.get("upstream_provider") for e in models]
        ids = [e.get("provider_generation_id") for e in models]
        if pin_provider:
            pinned = {"only": [pin_provider], "allow_fallbacks": False}
            request_ok = all(e.get("provider_routing") == pinned for e in models)
    pending = [gid for name, gid in zip(reported, ids)
               if not (isinstance(name, str) and name) and isinstance(gid, str) and gid]
    resolved = resolve_generations(pending, lookup, {} if generation_cache is None else generation_cache,
                                   delays) if lookup and pending else {}
    upstreams, lookup_errors = [], []
    for name, gid in zip(reported, ids):
        if not (isinstance(name, str) and name):
            name, error = resolved.get(gid, (None, "lookup unavailable" if gid else "no generation id"))
            if error:
                lookup_errors.append({"id": gid, "error": error})
        upstreams.append(name if isinstance(name, str) and name else None)
    routing_verified = None
    if pin_provider:
        target = normalize_provider_slug(pin_provider)
        if not request_ok or any(u and normalize_provider_slug(u) != target for u in upstreams):
            routing_verified = False
        elif upstreams and all(upstreams):
            routing_verified = True
    return {
        "observed_upstreams": upstreams,
        "unique_upstreams": list(dict.fromkeys(u for u in upstreams if u)),
        "routing_verified": routing_verified,
        "routing_lookup_errors": lookup_errors,
        "api_mode": ("chat-completions" if api_chat else "responses") if omp else "chat-completions",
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


def invoke_infinity(work, directory, turns, timeout, observe, *, max_cost=DEFAULT_MAX_COST,
                    pin_provider=None, source=None, progress_cb=None, total_deadline=None,
                    provider="openrouter", model=MODEL, reasoning=REASONING, env=None):
    hidden = work / ".infinity"
    hidden.mkdir(exist_ok=True)
    (hidden / "prompt").write_text(turns[0][1], encoding="utf-8")
    orch = {"provider": provider, "model": model, "reasoning": reasoning}
    if pin_provider:
        orch["routing"] = {"only": [pin_provider], "allow_fallbacks": False}
    config = build_agent_config({"orchestrator": orch}, max_usd=max_cost)
    config["trace_tool_arguments"] = True
    gate = hidden / "continue"
    if len(turns) == 2:
        config.update(follow_up=turns[1][1], follow_up_gate=str(gate.relative_to(work)))
    atomic_write_json(hidden / "agent-config.json", config)
    trace = hidden / "events"
    trace.unlink(missing_ok=True)
    stdout, stderr = directory / "stdout", directory / "stderr"
    started = time.monotonic()
    startup_seconds = None
    seen_events = 0
    observed_cost = 0.0
    code, error, boundary = None, None, False
    budget_reached = False
    command = ["sh", "-c", 'out=$1; err=$2; shift 2; exec "$@" > "$out" 2> "$err"',
               "trace", str(stdout), str(stderr), "sbcl", "--script", str(HERE / "bench-agent.lisp")]
    env = {**(os.environ if env is None else env), "INFINITY_PROVIDER": provider}
    if source and not (work / "src/load.lisp").is_file():
        env["INFINITY_SOURCE_ROOT"] = str(source)

    def run():
        code, _, _ = run_child(command, cwd=work, timeout=timeout, env=env)
        return code, time.monotonic() - started

    with ThreadPoolExecutor(max_workers=1) as executor:
        child = executor.submit(run)
        while not child.done():
            events = read_events(trace)
            if len(events) > seen_events:
                for ev in events[seen_events:]:
                    kind = ev.get("kind")
                    if kind == "ready" and startup_seconds is None:
                        startup_seconds = time.monotonic() - started
                        if progress_cb:
                            progress_cb("ready", f"boot {startup_seconds:.2f}s", total_deadline)
                    elif kind == "model":
                        usage = ev.get("usage") if isinstance(ev.get("usage"), dict) else {}
                        c = number(usage.get("cost"))
                        if c is not None:
                            observed_cost += c
                        if ev.get("error") == "Observed USD budget reached":
                            budget_reached = True
                        if progress_cb:
                            up = ev.get("upstream_provider") or "?"
                            ms = number(ev.get("ms")) or 0
                            progress_cb("model", f"{up} {ms / 1000:.2f}s ${observed_cost:.4f}", total_deadline)
                    elif kind == "tool" and progress_cb:
                        progress_cb("tool", f"{ev.get('status')}", total_deadline)
                seen_events = len(events)
            if len(turns) == 2 and not boundary:
                groups = split_infinity(events)
                if groups and groups[0][-1].get("kind") == "outcome":
                    can_run = observe(0, groups[0])
                    if max_cost and observed_cost >= max_cost:
                        can_run = False
                        budget_reached = True
                    atomic_write_json(gate, {"run": can_run})
                    boundary = True
            time.sleep(0.05)
        try:
            code, elapsed = child.result()
        except (TimeoutError, OSError) as exc:
            error, elapsed = str(exc), time.monotonic() - started
    if trace.is_file():
        shutil.copy2(trace, directory / "raw.jsonl")
    all_events = read_events(trace)
    groups = split_infinity(all_events)
    if any(e.get("error") == "Observed USD budget reached" for e in all_events):
        budget_reached = True
    if any(
        e.get("kind") == "outcome"
        and "Observed USD budget reached" in str((e.get("event") or {}).get("error") or "")
        for e in all_events
    ):
        budget_reached = True
    if len(turns) == 2 and not boundary and error is None:
        error = "Did not capture the build/warm boundary"
    if budget_reached and error is None:
        error = "Infinity observed cost limit reached"
    if code not in (0, None):
        error = f"Infinity exited {code} (see stderr)"
    return groups, {
        "exit": code, "error": error, "seconds": elapsed,
        "startup_seconds": startup_seconds,
        "timed_out": isinstance(child.exception(), TimeoutError),
        "budget_reached": budget_reached,
        "warm_boundary_observed": boundary if len(turns) == 2 else None,
    }


def invoke_omp(work, directory, turns, timeout, observe, *, max_cost=DEFAULT_MAX_COST,
               mode="everyday", pin_provider=None, progress_cb=None, total_deadline=None,
               provider="openrouter", model=MODEL, reasoning=REASONING, env=None):
    model_arg = f"{provider}/{model}"
    if mode == "controlled" and pin_provider:
        model_arg += f"@{pin_provider}"
    command = ["omp", "--mode", "rpc", "--no-ui", "--no-session", "--no-prewalk", "--offline",
               "--auto-approve", "--model", model_arg, "--thinking", reasoning,
               "--max-time", str(timeout), "--max-cost", str(max_cost)]
    started = time.monotonic()
    startup_seconds = None
    groups, durations = [], []
    code, error, timed_out, budget_reached, state, pid = None, None, False, False, {}, None
    with (directory / "raw.jsonl").open("wb") as trace, (directory / "stderr").open("wb") as err:
        try:
            with selectors.DefaultSelector() as selector:
                child_env = ({**os.environ, "OPENROUTER_API_KEY": load_openrouter_key()}
                             if env is None else env.copy())
                if mode == "controlled":
                    child_env["PI_OPENROUTER_RESPONSES"] = "0"
                proc = subprocess.Popen(command, cwd=work, env=child_env, stdin=subprocess.PIPE,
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
                            selected = info.get("model") or {}
                            compat = selected.get("compat") or {}
                            state = {
                                "thinking": info.get("thinkingLevel"),
                                "model": selected.get("id"),
                                "provider": selected.get("provider"),
                                "openrouter_routing": compat.get("openRouterRouting"),
                                "openrouter_api": (("chat-completions" if mode == "controlled" else "responses")
                                                   if provider == "openrouter" else None),
                            }
                            startup_seconds = time.monotonic() - started
                            if progress_cb:
                                progress_cb("ready", f"boot {startup_seconds:.2f}s", total_deadline)
                            break
                    if (state.get("thinking"), state.get("model"), state.get("provider")) != (reasoning, model, provider):
                        raise RuntimeError(f"OMP did not confirm {provider}/{model} at {reasoning} effort")
                    if mode == "controlled" and pin_provider and state.get("openrouter_routing") != {"only": [pin_provider]}:
                        raise RuntimeError(
                            f"OMP did not confirm openRouterRouting allowlist for {pin_provider!r}: "
                            f"{state.get('openrouter_routing')!r}"
                        )
                    cost = 0.0
                    charged = set()
                    for index, (name, prompt, _, _) in enumerate(turns):
                        events = []
                        groups.append(events)
                        turn_started = time.monotonic()
                        send("prompt", name, message=prompt)
                        while (event := next_event()) is not None:
                            if provider == "anthropic" and event.get("type") in ("tool_execution_start", "tool_execution_end"):
                                event["at_ms"] = (time.monotonic() - turn_started) * 1000
                            events.append(event)
                            if event.get("type") == "response" and event.get("id") == name:
                                if not event.get("success"):
                                    raise RuntimeError(event.get("error") or "OMP prompt failed")
                            if event.get("type") == "tool_execution_start" and progress_cb:
                                progress_cb("tool", str(event.get("toolName") or "tool"), total_deadline)
                            if event.get("type") == "message_end":
                                m = event.get("message") or {}
                                response = m.get("responseId")
                                if m.get("role") == "assistant" and provider == "anthropic":
                                    if m.get("stopReason") in ("error", "aborted"):
                                        raise RuntimeError(m.get("errorMessage") or "Anthropic request failed")
                                    if (m.get("provider"), m.get("model")) != (provider, model):
                                        raise RuntimeError("OMP response did not match the requested Anthropic model")
                                if m.get("role") == "assistant" and response not in charged:
                                    spent = usage_fields(m.get("usage") or {}, True)["usd"]
                                    if spent is not None:
                                        cost += spent
                                        if response:
                                            charged.add(response)
                                    if progress_cb:
                                        dur = number(m.get("duration")) or 0
                                        progress_cb("model", f"{dur / 1000:.2f}s ${cost:.4f}", total_deadline)
                                    if max_cost and cost >= max_cost and m.get("stopReason") != "stop":
                                        budget_reached = True
                                        raise RuntimeError("OMP observed cost limit reached")
                            if event.get("type") == "agent_end" and event.get("isTerminal", True):
                                break
                        durations.append(time.monotonic() - turn_started)
                        if not events or events[-1].get("type") != "agent_end" or not events[-1].get("isTerminal", True):
                            raise RuntimeError("OMP ended before a turn completed")
                        if not observe(index, events):
                            break
                        if max_cost and cost >= max_cost and index + 1 < len(turns):
                            budget_reached = True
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
    return groups, {
        "exit": code, "error": error, "seconds": time.monotonic() - started,
        "startup_seconds": startup_seconds,
        "timed_out": timed_out, "budget_reached": budget_reached,
        "state": state, "pid": pid, "turn_seconds": durations,
    }


# Task checks passed; routing_mismatch and unverified describe the measurement, not the agent.
SOLVED_STATUSES = ("passed", "unverified", "routing_mismatch")


def classify_turn_status(checks, process, skipped, model_error, routing_verified=True):
    if skipped:
        return "skipped"
    if process.get("timed_out"):
        return "timeout"
    if process.get("budget_reached") or any(m in str(model_error or "") for m in BUDGET_STOP_ERRORS):
        return "budget_reached"
    if checks and all(checks.values()) and not process.get("error"):
        if routing_verified is None:
            return "unverified"
        return "passed" if routing_verified else "routing_mismatch"
    return "failed"


def compare_one(harness, work, directory, turns, expected, timeout, warm_input, *,
                max_cost=DEFAULT_MAX_COST, mode="everyday", pin_provider=None,
                source=None, total_deadline=None, progress_prefix="", quiet=True, lookup=None):
    directory.mkdir(parents=True, exist_ok=True)
    results, runs = [], []
    omp = harness == "omp"
    invoke = invoke_omp if omp else invoke_infinity
    batches = (turns[:2], turns[2:]) if len(turns) == 3 else (turns,)
    generation_cache = {}
    max_process_usd = 0.0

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
        batch_timeout = timeout
        if skipped is None and total_deadline is not None:
            rem = total_deadline - time.monotonic()
            if rem <= 1.0:
                skipped = "Total run time limit reached"
            else:
                batch_timeout = min(timeout, max(1, int(rem)))
        if before is not None and skipped is None:
            seed_restart(work)
            journal = work / ".infinity/journal.jsonl"
            if not omp and journal.is_file():
                shutil.move(journal, directory / "warm-journal.jsonl")
        scope = directory / batch[0][0]
        scope.mkdir(exist_ok=True)
        snapshots = {}

        def observe(index, events):
            prereq = snapshots[0]["artifact_after"] if index else before
            snapshot = observe_turn(work, directory, batch[index], expected, prereq)
            snapshots[index] = snapshot
            ready = turn_completed(events, omp) and all(snapshot["checks"].values())
            if ready and index == 0 and len(batch) == 2:
                (work / batch[1][3]).write_bytes(warm_input)
            return ready

        def progress_cb(event_kind, detail, deadline):
            rem_s = f" | rem {max(0, int(deadline - time.monotonic()))}s" if deadline is not None else ""
            emit_progress(not quiet, f"[{progress_prefix} | {batch[0][0]}] {event_kind}: {detail}{rem_s}")

        groups, process = [], {}
        if skipped is None:
            emit_progress(not quiet, f"[{progress_prefix} | {batch[0][0]}] start (timeout {batch_timeout}s)")
            if omp:
                if getattr(invoke, "__module__", None) == __name__:
                    groups, process = invoke(
                        work, scope, batch, batch_timeout, observe,
                        max_cost=max_cost, mode=mode, pin_provider=pin_provider,
                        progress_cb=progress_cb, total_deadline=total_deadline,
                    )
                else:
                    groups, process = invoke(work, scope, batch, batch_timeout, observe)
            else:
                if getattr(invoke, "__module__", None) == __name__:
                    groups, process = invoke(
                        work, scope, batch, batch_timeout, observe,
                        max_cost=max_cost, pin_provider=pin_provider, source=source,
                        progress_cb=progress_cb, total_deadline=total_deadline,
                    )
                else:
                    groups, process = invoke(work, scope, batch, batch_timeout, observe)
            runs.append(process)
        prev_ms = 0
        process_usd = 0.0
        for index, turn in enumerate(batch):
            name, prompt, _, _ = turn
            events = groups[index] if index < len(groups) else []
            if index not in snapshots:
                prereq = snapshots[0]["artifact_after"] if index else before
                snapshots[index] = observe_turn(work, directory, turn, expected, prereq)
            snapshot = snapshots[index]
            out = directory / name
            out.mkdir(exist_ok=True)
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
                models = [e for e in events if e.get("kind") == "model" and e.get("error") not in BUDGET_STOP_ERRORS]
                max_verified = bool(models and all(e.get("provider") == "openrouter"
                                    and e.get("model") == MODEL and e.get("reasoning") == {"effort": REASONING}
                                    for e in models))
                ready_ev = next((e for e in events if e.get("kind") == "ready"), None)
                start_offset_ms = (ready_ev.get("ms") or 0) if (index == 0 and ready_ev) else prev_ms
                end_ms = finished.get("at_ms", finished.get("ms"))
                seconds = (end_ms - start_offset_ms) / 1000 if end_ms is not None else None
                prev_ms = end_ms if end_ms is not None else prev_ms
                pid = finished.get("pid")
                session_id = outcome.get("session_id")
                model_error = outcome.get("error")
            checks = snapshot["checks"]
            checks.update(completed=turn_completed(events, omp), max_verified=max_verified)
            pinned = pin_provider if mode == "controlled" else None
            routing_info = verify_upstreams(
                events, omp, pin_provider=pinned, lookup=lookup,
                generation_cache=generation_cache, process_state=process.get("state"),
            )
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
            turn_skipped = skipped or (
                "Build did not pass" if name == "warm" and not events
                and not all(results[0]["checks"].values()) else None
            )
            metrics = summarize(events, omp)
            if metrics.get("observed_usd") is not None:
                process_usd += metrics["observed_usd"]
            status = classify_turn_status(checks, process, turn_skipped, model_error,
                                          routing_info["routing_verified"] if pinned else True)
            result = {
                "turn": name, "status": status, "seconds": seconds, "pid": pid, "session_id": session_id,
                "skipped": turn_skipped, "error": model_error,
                **snapshot, **metrics, **routing_info, "calls": call_log(events, omp), "reuse_evidence": evidence,
            }
            results.append(result)
            atomic_write_json(out / "summary.json", result)
            emit_progress(
                not quiet,
                f"[{progress_prefix} | {name}] -> {status.upper()} "
                f"({seconds:.2f}s, mc={metrics['model_calls']}, tc={metrics['tool_calls']}, "
                f"upstreams={routing_info['unique_upstreams']})"
                if seconds is not None else
                f"[{progress_prefix} | {name}] -> {status.upper()} (mc={metrics['model_calls']}, tc={metrics['tool_calls']})",
            )
        max_process_usd = max(max_process_usd, process_usd)

    observed_total_usd = sum(t["observed_usd"] for t in results if t.get("observed_usd") is not None)
    has_any_usd = any(t.get("observed_usd") is not None for t in results)
    startup_values = [p["startup_seconds"] for p in runs if p.get("startup_seconds") is not None]
    turn_values = [t["seconds"] for t in results if t.get("seconds") is not None]
    statuses = [t["status"] for t in results]
    if statuses and all(s == "skipped" for s in statuses):
        overall_status = "skipped"
    elif statuses and all(s == "passed" for s in statuses):
        overall_status = "passed"
    else:
        overall_status = next((s for s in ("timeout", "budget_reached", "failed", "routing_mismatch",
                                           "unverified") if s in statuses), "failed")
    return {
        "harness": harness, "status": overall_status, "runs": runs, "turns": results,
        "seconds": sum(process["seconds"] for process in runs),
        "startup_seconds": round(sum(startup_values), 4) if startup_values else None,
        "turn_seconds": round(sum(turn_values), 4) if turn_values else None,
        "cost_limit_usd": max_cost,
        "observed_usd": round(observed_total_usd, 8) if has_any_usd else None,
        "cost_overshoot_usd": round(max(0.0, max_process_usd - max_cost), 8) if (has_any_usd and max_cost) else 0.0,
        "cost_note": "Observed USD limit stops further requests; an in-flight request can slightly overshoot.",
        "warm_session": "same process and conversation" if len(turns) == 3 else None,
        "restart_session": "new process and conversation in the same workspace" if len(turns) == 3 else None,
        "cost_source": "OMP OpenRouter usage.cost.total (estimates not distinguished in trace)" if omp
                       else "OpenRouter usage.cost",
    }


def aggregate(trials):
    """Per-harness medians over solved trials; medians resist the large run-to-run variance."""
    records = {}
    for trial in trials:
        for result in trial["harnesses"]:
            records.setdefault(result["harness"], []).append(result)

    def total(result, key):
        values = [turn.get(key) for turn in result.get("turns", [])]
        return sum(values) if values and None not in values else None

    def median(values):
        values = [v for v in values if v is not None]
        return round(statistics.median(values), 8) if values else None

    out = {}
    for harness, results in records.items():
        solved = [r for r in results if r.get("status") in SOLVED_STATUSES]
        out[harness] = {
            "trials": len(results),
            "solved": len(solved),
            "statuses": dict(Counter(r.get("status") for r in results)),
            "median_model_calls": median(total(r, "model_calls") for r in solved),
            "median_tool_calls": median(total(r, "tool_calls") for r in solved),
            "median_tool_errors": median(total(r, "tool_errors") for r in solved),
            "median_seconds": median(r.get("turn_seconds") for r in solved),
            "median_usd": median(r.get("observed_usd") for r in solved),
        }
    return out


def run_workload(workload, *, harnesses=("omp", "infinity"), trials=1, mode="everyday",
                 pin_provider=None, source=ROOT, output=None, timeout=TIMEOUT,
                 max_cost=DEFAULT_MAX_COST, max_total_seconds=0, quiet=False):
    """Run WORKLOAD for each harness and trial; return the summary also written to OUTPUT/summary.json.

    Paired runs alternate harness order per trial. A single harness runs its trials concurrently
    because they share nothing, which keeps self-improvement iterations short.
    """
    if output is None:
        base = ROOT / ".evaluations"
        base.mkdir(exist_ok=True)
        output = Path(tempfile.mkdtemp(prefix=f"harness-compare-{workload}-{mode}-", dir=base))
    else:
        output.mkdir(mode=0o700, parents=True)
    total_limit = max_total_seconds if max_total_seconds > 0 else max(timeout * 4 * trials, 300)
    run_started = time.monotonic()
    total_deadline = run_started + total_limit
    try:
        api_key = load_openrouter_key()
    except Exception:
        api_key = None
    lookup = (lambda gid: lookup_generation(gid, api_key)) if api_key else None
    paired = len(harnesses) > 1
    trials_out = [{"trial": n, "order": list(harnesses if not paired or n % 2 else harnesses[::-1]),
                   "harnesses": []} for n in range(1, trials + 1)]
    lock = threading.Lock()
    interrupted = False

    def build_summary():
        return {
            "workload": workload, "mode": mode, "pin_provider": pin_provider,
            "source": str(source), "output": str(output), "model": MODEL, "reasoning": REASONING,
            "timeout_seconds_per_process": timeout,
            "max_total_seconds": total_limit,
            "max_usd_per_process": max_cost,
            "omp_max_usd_per_process": max_cost,
            "elapsed_seconds": round(time.monotonic() - run_started, 3),
            "interrupted": interrupted,
            "aggregate": aggregate(trials_out),
            "trials": trials_out,
            "harnesses": [h for trial in trials_out for h in trial["harnesses"]],
        }

    def run_trial(record, tmp, staging, turns, expected, warm_input):
        trial_dir = output if trials == 1 else output / f"trial-{record['trial']}"
        trial_dir.mkdir(exist_ok=True)
        for harness in record["order"]:
            work = Path(tmp) / f"t{record['trial']}-{harness}"
            prepare_harness_work(staging, work, harness, source, workload)
            prefix = f"{workload} | {mode} | t{record['trial']}/{trials} | {harness}"
            try:
                result = compare_one(
                    harness, work, trial_dir / harness, turns, expected, timeout, warm_input,
                    max_cost=max_cost, mode=mode, pin_provider=pin_provider,
                    source=source, total_deadline=total_deadline, progress_prefix=prefix,
                    quiet=quiet, lookup=lookup,
                )
            except OSError as exc:
                result = {"harness": harness, "status": "failed", "error": str(exc)}
            with lock:
                record["harnesses"].append(result)
                atomic_write_json(output / "summary.json", build_summary())

    try:
        with tempfile.TemporaryDirectory(prefix="harness-work-") as tmp:
            staging = Path(tmp) / "seed"
            staging.mkdir()
            turns, expected = seed(staging, source, workload)
            warm_input = None
            if workload == "reuse":
                warm_log = staging / turns[1][3]
                warm_input = warm_log.read_bytes()
                warm_log.unlink()
            shared = (tmp, staging, turns, expected, warm_input)
            if paired:
                for record in trials_out:
                    run_trial(record, *shared)
            else:
                with ThreadPoolExecutor(max_workers=trials) as pool:
                    for future in [pool.submit(run_trial, record, *shared) for record in trials_out]:
                        future.result()
    except KeyboardInterrupt:
        interrupted = True
        emit_progress(not quiet, "[interrupted] saving partial summary…")
    finally:
        with lock:
            summary = build_summary()
            atomic_write_json(output / "summary.json", summary)
    return summary


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("workload", choices=("log-stats", "reuse", *TASKS), default="log-stats", nargs="?")
    parser.add_argument("--mode", choices=("everyday", "controlled"), default="everyday",
                        help="everyday uses harness defaults; controlled pins API + OpenRouter upstream")
    parser.add_argument("--pin-provider", help="OpenRouter upstream provider slug (required for --mode controlled)")
    parser.add_argument("--trials", type=int, default=1, help="number of paired trials (alternating harness order)")
    parser.add_argument("--infinity-only", action="store_true", help="skip OMP; trials then run concurrently")
    parser.add_argument("--source", type=Path, default=ROOT, help="repository snapshot with src/load.lisp")
    parser.add_argument("--output", type=Path, help="new directory for traces and summary")
    parser.add_argument("--timeout", type=int, default=TIMEOUT, help=f"per-process deadline, 1–{MAX_TIMEOUT} seconds")
    parser.add_argument("--max-cost", type=float, default=DEFAULT_MAX_COST,
                        help="symmetric per-process observed USD cap for both harnesses")
    parser.add_argument("--max-total-seconds", type=int, default=0,
                        help="overall wall-clock deadline across all trials/phases (0 = auto)")
    parser.add_argument("--quiet", action="store_true", help="suppress live stderr progress lines")
    args = parser.parse_args()
    if not 1 <= args.timeout <= MAX_TIMEOUT:
        parser.error(f"--timeout must be between 1 and {MAX_TIMEOUT} seconds")
    if args.trials < 1 or args.trials > 10:
        parser.error("--trials must be between 1 and 10")
    if args.max_cost <= 0:
        parser.error("--max-cost must be positive")
    if args.mode == "controlled" and not args.pin_provider:
        parser.error("--pin-provider is required when --mode controlled")
    source = args.source.resolve()
    if not regular_in(source, "src/load.lisp"):
        parser.error("--source must contain a regular src/load.lisp")
    summary = run_workload(
        args.workload, harnesses=("infinity",) if args.infinity_only else ("omp", "infinity"),
        trials=args.trials, mode=args.mode, pin_provider=args.pin_provider, source=source,
        output=args.output.resolve() if args.output else None, timeout=args.timeout,
        max_cost=args.max_cost, max_total_seconds=args.max_total_seconds, quiet=args.quiet,
    )
    print(json.dumps(summary, indent=2))
    print(f"Artifacts: {summary['output']}")
    ok = (not summary["interrupted"]) and bool(summary["harnesses"]) and all(
        "runs" in result
        and result.get("status") == "passed"
        and all(run.get("exit") == 0 and not run.get("error") for run in result["runs"])
        and all(all(turn["checks"].values()) for turn in result["turns"])
        for result in summary["harnesses"]
    )
    return int(not ok)


if __name__ == "__main__":
    raise SystemExit(main())
