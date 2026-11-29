#!/usr/bin/env python3
"""Compare installed Oh My Pi and local Infinity on matched workloads."""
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
import sys
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request

from bench_runner import BUDGET_STOP_ERRORS, HERE, ROOT, atomic_write_json, build_agent_config, run_child
from lisp_first_eval import BENCHMARK_CASES, _setup_log_stats_goal_only_turn2, load_openrouter_key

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
CODE_FIX_PROMPT = (
    "Fix the bugs in invoice.py so the existing test suite in test_invoice.py passes. "
    "Do not modify test_invoice.py, add external dependencies, or inspect outside the workspace. "
    "Run the test suite once to verify your fix."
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

CODE_FIX_INVOICE_PY = '''"""Small order invoice summarizer with intentional bugs for benchmark testing."""


def summarize_invoice(items, tax_rate=0.0):
    """Summarize order line items into subtotal, volume discount, tax, total, and per-SKU totals.

    Each item is a dict with keys:
      - sku (str)
      - qty (int, must be > 0)
      - unit_price (int or float, must be >= 0)
      - exempt (optional bool, default False)

    Rules:
      - Raise ValueError if qty is not a positive integer (bools rejected) or unit_price < 0.
      - Merge duplicate SKUs in by_sku: {sku: {"qty": int, "subtotal": float}}.
      - Volume discount on subtotal based on total quantity across all items:
          >= 10 units -> 10%
          >= 5 units  -> 5%
          otherwise   -> 0%
      - Tax applies only to non-exempt items after the proportional volume discount:
          tax = round(taxable_subtotal * (1 - discount_rate) * tax_rate, 2)
      - Round subtotal, discount, tax, and total to 2 decimal places, with
        total = round(subtotal - discount + tax, 2).
    """
    by_sku = {}
    subtotal = 0.0
    taxable_subtotal = 0.0
    total_qty = 0

    for item in items:
        sku = item["sku"]
        qty = item["qty"]
        unit_price = item["unit_price"]
        line_total = qty * unit_price
        subtotal += line_total
        total_qty += qty
        if not item.get("exempt", False):
            taxable_subtotal += line_total
        # Bug: overwrites instead of aggregating duplicate SKUs.
        by_sku[sku] = {"qty": qty, "subtotal": round(line_total, 2)}

    # Bug: strict > misses the 5- and 10-unit tier boundaries.
    if total_qty > 10:
        discount_rate = 0.10
    elif total_qty > 5:
        discount_rate = 0.05
    else:
        discount_rate = 0.0

    subtotal = round(subtotal, 2)
    discount = round(subtotal * discount_rate, 2)
    # Bug: taxes full subtotal before discount and ignores tax-exempt items.
    tax = round(subtotal * tax_rate, 2)
    total = round(subtotal - discount + tax, 2)
    return {
        "subtotal": subtotal,
        "discount": discount,
        "tax": tax,
        "total": total,
        "by_sku": by_sku,
    }
'''

CODE_FIX_TEST_PY = '''import unittest

from invoice import summarize_invoice


class InvoiceTests(unittest.TestCase):
    def test_basic_no_discount(self):
        result = summarize_invoice(
            [{"sku": "A", "qty": 2, "unit_price": 12.50}],
            tax_rate=0.10,
        )
        self.assertEqual(result["subtotal"], 25.0)
        self.assertEqual(result["discount"], 0.0)
        self.assertEqual(result["tax"], 2.5)
        self.assertEqual(result["total"], 27.5)
        self.assertEqual(result["by_sku"], {"A": {"qty": 2, "subtotal": 25.0}})

    def test_volume_discount_boundaries(self):
        five = summarize_invoice([{"sku": "B", "qty": 5, "unit_price": 20.0}], tax_rate=0.0)
        self.assertEqual(five["discount"], 5.0)
        self.assertEqual(five["total"], 95.0)

        ten = summarize_invoice([{"sku": "B", "qty": 10, "unit_price": 20.0}], tax_rate=0.0)
        self.assertEqual(ten["discount"], 20.0)
        self.assertEqual(ten["total"], 180.0)

    def test_duplicate_skus_merge(self):
        result = summarize_invoice(
            [
                {"sku": "PEN", "qty": 3, "unit_price": 2.0},
                {"sku": "PEN", "qty": 2, "unit_price": 2.0},
            ],
            tax_rate=0.0,
        )
        self.assertEqual(result["by_sku"], {"PEN": {"qty": 5, "subtotal": 10.0}})
        self.assertEqual(result["discount"], 0.5)
        self.assertEqual(result["total"], 9.5)

    def test_tax_after_discount_excludes_exempt_items(self):
        result = summarize_invoice(
            [
                {"sku": "BOOK", "qty": 5, "unit_price": 10.0, "exempt": True},
                {"sku": "LAMP", "qty": 5, "unit_price": 20.0, "exempt": False},
            ],
            tax_rate=0.10,
        )
        # total_qty=10 -> 10% discount; taxable_subtotal=100 -> discounted=90 -> tax=9.0
        self.assertEqual(result["subtotal"], 150.0)
        self.assertEqual(result["discount"], 15.0)
        self.assertEqual(result["tax"], 9.0)
        self.assertEqual(result["total"], 144.0)

    def test_invalid_inputs_raise_value_error(self):
        with self.assertRaises(ValueError):
            summarize_invoice([{"sku": "X", "qty": 0, "unit_price": 5.0}])
        with self.assertRaises(ValueError):
            summarize_invoice([{"sku": "X", "qty": -2, "unit_price": 5.0}])
        with self.assertRaises(ValueError):
            summarize_invoice([{"sku": "X", "qty": 1, "unit_price": -0.01}])
        with self.assertRaises(ValueError):
            summarize_invoice([{"sku": "X", "qty": True, "unit_price": 5.0}])


if __name__ == "__main__":
    unittest.main()
'''

CODE_FIX_HIDDEN_CHECK = '''
from invoice import summarize_invoice

# Empty order
empty = summarize_invoice([], tax_rate=0.2)
assert empty == {"subtotal": 0.0, "discount": 0.0, "tax": 0.0, "total": 0.0, "by_sku": {}}, empty

# Zero unit_price is valid; duplicate SKUs with different prices accumulate cleanly
mixed = summarize_invoice(
    [
        {"sku": "FREE", "qty": 4, "unit_price": 0.0, "exempt": True},
        {"sku": "ITEM", "qty": 3, "unit_price": 10.0},
        {"sku": "ITEM", "qty": 3, "unit_price": 12.0},
    ],
    tax_rate=0.08,
)
# total_qty=10 -> 10% discount; subtotal=66.0; discount=6.6; taxable=66*0.9*0.08=4.752 -> 4.75; total=64.15
assert mixed["subtotal"] == 66.0, mixed
assert mixed["discount"] == 6.6, mixed
assert mixed["tax"] == 4.75, mixed
assert mixed["total"] == 64.15, mixed
assert mixed["by_sku"]["ITEM"] == {"qty": 6, "subtotal": 66.0}, mixed
assert mixed["by_sku"]["FREE"] == {"qty": 4, "subtotal": 0.0}, mixed

# Non-integer float qty must raise ValueError
try:
    summarize_invoice([{"sku": "BAD", "qty": 1.5, "unit_price": 10.0}])
except ValueError:
    pass
else:
    raise AssertionError("Float qty should raise ValueError")
'''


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
    del source  # Infinity's core src/ is staged per-harness only when needed (reuse).
    if workload == "code-fix":
        (work / "invoice.py").write_text(CODE_FIX_INVOICE_PY, encoding="utf-8")
        (work / "test_invoice.py").write_text(CODE_FIX_TEST_PY, encoding="utf-8")
        test_hash = hashlib.sha256(CODE_FIX_TEST_PY.encode("utf-8")).hexdigest()
        return [("single", CODE_FIX_PROMPT, "invoice.py", "test_invoice.py")], {
            "__workload__": "code-fix",
            "test_sha256": test_hash,
        }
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
    # Only Infinity's reuse workload needs a disposable copy of src/ to activate src/extensions/*.lisp.
    # OMP never receives Infinity's Lisp core files as distractors.
    if harness == "infinity" and workload == "reuse":
        core = work / "src"
        core.mkdir(exist_ok=True)
        for path in sorted((source / "src").glob("*.lisp")):
            if path.is_file() and not path.is_symlink():
                shutil.copy2(path, core / path.name)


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


def observe_code_fix(work, directory, expected):
    path = directory / "single"
    path.mkdir(exist_ok=True)
    invoice_bytes = read_output(work, "invoice.py", 131072)
    test_bytes = read_output(work, "test_invoice.py", 131072)
    if invoice_bytes is not None:
        (path / "invoice.py").write_bytes(invoice_bytes)
    tests_unchanged = (
        test_bytes is not None
        and hashlib.sha256(test_bytes).hexdigest() == expected["test_sha256"]
    )
    extra_files = []
    for item in work.rglob("*"):
        if not item.is_file() and not item.is_symlink():
            continue
        rel = item.relative_to(work)
        if any(part in (".infinity", "__pycache__") for part in rel.parts):
            continue
        if rel.as_posix() not in ("invoice.py", "test_invoice.py"):
            extra_files.append(rel.as_posix())
    existing_pass = False
    hidden_pass = False
    if invoice_bytes is not None and tests_unchanged:
        try:
            code, _, _ = run_child(
                [sys.executable, "-B", "-m", "unittest", "test_invoice.py"],
                cwd=work, timeout=15,
            )
            existing_pass = code == 0
        except (TimeoutError, OSError):
            existing_pass = False
        try:
            code, _, _ = run_child(
                [sys.executable, "-B", "-c", CODE_FIX_HIDDEN_CHECK],
                cwd=work, timeout=15,
            )
            hidden_pass = code == 0
        except (TimeoutError, OSError):
            hidden_pass = False
    checks = {
        "tests_unchanged": tests_unchanged,
        "existing_tests_pass": existing_pass,
        "hidden_tests_pass": hidden_pass,
        "only_expected_changes": not extra_files,
    }
    return {"checks": checks, "artifact_before": None, "artifact_after": {}}


def observe_turn(work, directory, turn, expected, before=None):
    if expected.get("__workload__") == "code-fix":
        return observe_code_fix(work, directory, expected)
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


def fetch_openrouter_generation_provider(gen_id, api_key, cache=None):
    """Query OpenRouter's generation endpoint to identify the actual upstream provider."""
    if not isinstance(gen_id, str) or not gen_id or not api_key:
        return None
    if cache is not None and gen_id in cache:
        return cache[gen_id]
    url = "https://openrouter.ai/api/v1/generation?" + urllib.parse.urlencode({"id": gen_id})
    req = urllib.request.Request(url, headers={"Authorization": f"Bearer {api_key}"})
    provider_name = None
    for delay in (1.0, 2.0, 3.0, 4.0, 0.0):
        try:
            with urllib.request.urlopen(req, timeout=15) as resp:
                body = json.loads(resp.read().decode("utf-8", errors="replace"))
            data = body.get("data") if isinstance(body, dict) else None
            if isinstance(data, dict):
                name = data.get("provider_name")
                if not (isinstance(name, str) and name):
                    responses = data.get("provider_responses")
                    if isinstance(responses, list) and responses and isinstance(responses[-1], dict):
                        name = responses[-1].get("provider_name")
                if isinstance(name, str) and name:
                    provider_name = name
                    break
        except (urllib.error.URLError, TimeoutError, ValueError, OSError):
            pass
        if delay:
            time.sleep(delay)
    if cache is not None:
        cache[gen_id] = provider_name
    return provider_name


def verify_upstreams(events, omp, pin_provider=None, api_key=None, fetch_generation=None,
                     generation_cache=None, process_state=None):
    """Collect observed OpenRouter upstreams and verify pinning when requested."""
    upstreams = []
    api_chat_completions = True
    request_routing_ok = True
    if omp:
        models = omp_messages(events)
        fetcher = fetch_generation or (
            lambda gid: fetch_openrouter_generation_provider(gid, api_key, cache=generation_cache)
        )
        for msg in models:
            payload = msg.get("providerPayload")
            if isinstance(payload, dict) and payload.get("type") == "openaiResponsesHistory":
                api_chat_completions = False
            gid = msg.get("responseId")
            upstreams.append(fetcher(gid) if (gid and (pin_provider or api_key or fetch_generation)) else None)
        if pin_provider:
            routing_cfg = (process_state or {}).get("openrouter_routing")
            request_routing_ok = (
                routing_cfg == {"only": [pin_provider]}
                and (process_state or {}).get("openrouter_api") == "chat-completions"
                and api_chat_completions
            )
    else:
        models = [e for e in events if e.get("kind") == "model" and e.get("error") not in BUDGET_STOP_ERRORS]
        expected_routing = {"only": [pin_provider], "allow_fallbacks": False} if pin_provider else None
        for ev in models:
            upstreams.append(ev.get("upstream_provider"))
            if expected_routing is not None and ev.get("provider_routing") != expected_routing:
                request_routing_ok = False
    unique = []
    for name in upstreams:
        if isinstance(name, str) and name and name not in unique:
            unique.append(name)
    routing_verified = None
    if pin_provider:
        target = normalize_provider_slug(pin_provider)
        routing_verified = bool(
            request_routing_ok
            and upstreams
            and all(isinstance(u, str) and normalize_provider_slug(u) == target for u in upstreams)
        )
    return {
        "observed_upstreams": upstreams,
        "unique_upstreams": unique,
        "routing_verified": routing_verified,
        "api_mode": ("chat-completions" if api_chat_completions else "responses") if omp else "chat-completions",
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
                    pin_provider=None, source=None, progress_cb=None, total_deadline=None):
    hidden = work / ".infinity"
    hidden.mkdir(exist_ok=True)
    (hidden / "prompt").write_text(turns[0][1], encoding="utf-8")
    orch = {"provider": "openrouter", "model": MODEL, "reasoning": REASONING}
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
    env = {**os.environ, "INFINITY_PROVIDER": "openrouter"}
    if source and not (work / "src/load.lisp").is_file():
        env["INFINITY_SOURCE_ROOT"] = str(source)
    with ThreadPoolExecutor(max_workers=1) as executor:
        child = executor.submit(run_child, command, cwd=work, timeout=timeout, env=env)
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
            code, _, _ = child.result()
        except (TimeoutError, OSError) as exc:
            error = str(exc)
    elapsed = time.monotonic() - started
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
               mode="everyday", pin_provider=None, progress_cb=None, total_deadline=None):
    model_arg = f"openrouter/{MODEL}@{pin_provider}" if (mode == "controlled" and pin_provider) else f"openrouter/{MODEL}"
    command = ["omp", "--mode", "rpc", "--no-ui", "--no-session", "--no-prewalk", "--offline",
               "--auto-approve", "--model", model_arg, "--thinking", REASONING,
               "--max-time", str(timeout), "--max-cost", str(max_cost)]
    started = time.monotonic()
    startup_seconds = None
    groups, durations = [], []
    code, error, timed_out, budget_reached, state, pid = None, None, False, False, {}, None
    with (directory / "raw.jsonl").open("wb") as trace, (directory / "stderr").open("wb") as err:
        try:
            with selectors.DefaultSelector() as selector:
                env = {**os.environ, "OPENROUTER_API_KEY": load_openrouter_key()}
                if mode == "controlled":
                    env["PI_OPENROUTER_RESPONSES"] = "0"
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
                            compat = model.get("compat") or {}
                            state = {
                                "thinking": info.get("thinkingLevel"),
                                "model": model.get("id"),
                                "provider": model.get("provider"),
                                "openrouter_routing": compat.get("openRouterRouting"),
                                "openrouter_api": "chat-completions" if mode == "controlled" else "responses",
                            }
                            startup_seconds = time.monotonic() - started
                            if progress_cb:
                                progress_cb("ready", f"boot {startup_seconds:.2f}s", total_deadline)
                            break
                    if (state.get("thinking"), state.get("model"), state.get("provider")) != (
                        REASONING, MODEL, "openrouter"
                    ):
                        raise RuntimeError("OMP did not confirm the requested model/provider and max effort")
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
                            events.append(event)
                            if event.get("type") == "response" and event.get("id") == name:
                                if not event.get("success"):
                                    raise RuntimeError(event.get("error") or "OMP prompt failed")
                            if event.get("type") == "tool_execution_start" and progress_cb:
                                progress_cb("tool", str(event.get("toolName") or "tool"), total_deadline)
                            if event.get("type") == "message_end":
                                m = event.get("message") or {}
                                response = m.get("responseId")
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


def classify_turn_status(checks, process, skipped, model_error):
    if skipped:
        return "skipped"
    if process.get("timed_out"):
        return "timeout"
    if process.get("budget_reached") or any(m in str(model_error or "") for m in BUDGET_STOP_ERRORS):
        return "budget_reached"
    if checks and all(checks.values()) and not process.get("error"):
        return "passed"
    return "failed"


def compare_one(harness, work, directory, turns, expected, timeout, warm_input, *,
                max_cost=DEFAULT_MAX_COST, mode="everyday", pin_provider=None,
                source=None, total_deadline=None, progress_prefix="", quiet=True,
                fetch_generation=None, api_key=None):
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
            routing_info = verify_upstreams(
                events, omp, pin_provider=pin_provider if mode == "controlled" else None,
                api_key=api_key, fetch_generation=fetch_generation,
                generation_cache=generation_cache, process_state=process.get("state"),
            )
            if mode == "controlled" and pin_provider:
                checks["routing_verified"] = bool(routing_info["routing_verified"])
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
            status = classify_turn_status(checks, process, turn_skipped, model_error)
            result = {
                "turn": name, "status": status, "seconds": seconds, "pid": pid, "session_id": session_id,
                "skipped": turn_skipped, "error": model_error,
                **snapshot, **metrics, **routing_info, "reuse_evidence": evidence,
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
    if any(s == "timeout" for s in statuses):
        overall_status = "timeout"
    elif any(s == "budget_reached" for s in statuses):
        overall_status = "budget_reached"
    elif statuses and all(s == "passed" for s in statuses):
        overall_status = "passed"
    elif statuses and all(s == "skipped" for s in statuses):
        overall_status = "skipped"
    else:
        overall_status = "failed"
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


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("workload", choices=("log-stats", "reuse", "code-fix"), default="log-stats", nargs="?")
    parser.add_argument("--mode", choices=("everyday", "controlled"), default="everyday",
                        help="everyday uses harness defaults; controlled pins API + OpenRouter upstream")
    parser.add_argument("--pin-provider", help="OpenRouter upstream provider slug (required for --mode controlled)")
    parser.add_argument("--trials", type=int, default=1, help="number of paired trials (alternating harness order)")
    parser.add_argument("--infinity-only", action="store_true", help="skip OMP for a source ablation")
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
    if args.output:
        output = args.output.resolve()
        output.mkdir(mode=0o700, parents=True)
    else:
        base = ROOT / ".evaluations"
        base.mkdir(exist_ok=True)
        output = Path(tempfile.mkdtemp(prefix=f"harness-compare-{args.workload}-{args.mode}-", dir=base))

    total_limit = args.max_total_seconds if args.max_total_seconds > 0 else max(args.timeout * 4 * args.trials, 300)
    run_started = time.monotonic()
    total_deadline = run_started + total_limit
    api_key = None
    try:
        api_key = load_openrouter_key()
    except Exception:
        api_key = None

    trials_out = []
    interrupted = False

    def build_summary():
        # Preserve legacy top-level "harnesses" when trials == 1 while always including full "trials".
        flat = trials_out[0]["harnesses"] if len(trials_out) == 1 else [
            h for tr in trials_out for h in tr["harnesses"]
        ]
        return {
            "workload": args.workload, "mode": args.mode, "pin_provider": args.pin_provider,
            "source": str(source), "model": MODEL, "reasoning": REASONING,
            "timeout_seconds_per_process": args.timeout,
            "max_total_seconds": total_limit,
            "max_usd_per_process": args.max_cost,
            "omp_max_usd_per_process": args.max_cost,
            "elapsed_seconds": round(time.monotonic() - run_started, 3),
            "interrupted": interrupted,
            "trials": trials_out,
            "harnesses": flat,
        }

    try:
        with tempfile.TemporaryDirectory(prefix="harness-work-") as tmp:
            staging = Path(tmp) / "seed"
            staging.mkdir()
            turns, expected = seed(staging, source, args.workload)
            warm_input = None
            if args.workload == "reuse":
                warm_log = staging / turns[1][3]
                warm_input = warm_log.read_bytes()
                warm_log.unlink()

            for trial in range(1, args.trials + 1):
                if args.infinity_only:
                    order = ("infinity",)
                else:
                    order = ("omp", "infinity") if (trial % 2 == 1) else ("infinity", "omp")
                trial_dir = output if args.trials == 1 else output / f"trial-{trial}"
                trial_dir.mkdir(exist_ok=True)
                trial_results = []
                trial_record = {"trial": trial, "order": list(order), "harnesses": trial_results}
                trials_out.append(trial_record)
                for harness in order:
                    work = Path(tmp) / f"t{trial}-{harness}"
                    prepare_harness_work(staging, work, harness, source, args.workload)
                    prefix = f"{args.workload} | {args.mode} | t{trial}/{args.trials} | {harness}"
                    try:
                        result = compare_one(
                            harness, work, trial_dir / harness, turns, expected, args.timeout, warm_input,
                            max_cost=args.max_cost, mode=args.mode, pin_provider=args.pin_provider,
                            source=source, total_deadline=total_deadline, progress_prefix=prefix,
                            quiet=args.quiet, api_key=api_key,
                        )
                    except OSError as exc:
                        result = {"harness": harness, "status": "failed", "error": str(exc)}
                    trial_results.append(result)
                    atomic_write_json(output / "summary.json", build_summary())
    except KeyboardInterrupt:
        interrupted = True
        emit_progress(not args.quiet, "[interrupted] saving partial summary…")
    finally:
        summary = build_summary()
        atomic_write_json(output / "summary.json", summary)

    print(json.dumps(summary, indent=2))
    print(f"Artifacts: {output}")
    all_harnesses = summary["harnesses"]
    ok = (not interrupted) and bool(all_harnesses) and all(
        "runs" in result
        and result.get("status") == "passed"
        and all(run.get("exit") == 0 and not run.get("error") for run in result["runs"])
        and all(all(turn["checks"].values()) for turn in result["turns"])
        for result in all_harnesses
    )
    return int(not ok)


if __name__ == "__main__":
    raise SystemExit(main())
