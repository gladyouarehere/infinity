import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

from harness_compare import (
    CODE_FIX_INVOICE_PY, EXTENSION, MODEL, REASONING, SCRIPT, compare_one, observe_turn,
    prepare_harness_work, reuse_evidence, reuse_turn, seed, split_infinity, summarize,
    verify_upstreams,
)


class HarnessCompareTests(unittest.TestCase):
    def test_omp_counts_final_records_and_preserves_missing_usage(self):
        assistant = {"role": "assistant", "responseId": "one", "usage": {
            "input": 2, "cacheRead": 4, "cacheWrite": 0, "output": 3,
            "totalTokens": 9, "cost": {"total": 0.001},
        }}
        start = {"type": "tool_execution_start", "toolCallId": "call"}
        events = [
            {"type": "message_start", "message": assistant},
            {"type": "message_end", "message": assistant},
            {"type": "message_end", "message": assistant},
            start, {**start, "type": "tool_execution_end", "isError": True}, start,
            {"type": "message_end", "message": {"role": "toolResult", "toolCallId": "call"}},
            {"type": "agent_end", "messages": [assistant]},
        ]
        result = summarize(events, True)
        self.assertEqual((result["model_calls"], result["tool_calls"], result["tool_errors"]), (1, 1, 1))
        self.assertEqual((result["input_tokens"], result["usage_reports"], result["usd"]), (6, 1, 0.001))
        self.assertIsNone(result["reasoning_tokens"])

    def test_infinity_splits_turns_and_retains_partial_trace(self):
        model = {"kind": "model", "usage": {"prompt_tokens": 6, "total_tokens": 9}}
        outcome = {"kind": "outcome"}
        first, partial = split_infinity([model, outcome, model])
        self.assertEqual(first, [model, outcome])
        self.assertEqual(partial, [model])
        self.assertEqual(summarize(first, False)["total_tokens"], 9)
        self.assertIsNone(summarize(partial, False)["usd"])

    def test_reuse_grades_at_boundary_and_requires_actual_call_evidence(self):
        build = ("build", "", "stats.json", "logs/app.log")
        warm = reuse_turn("warm", "logs/day2.log")
        stats = {"db": {"requests": 1, "errors": 1, "max_latency_ms": 1}}
        with tempfile.TemporaryDirectory() as root:
            path = Path(root)
            work, artifacts = path / "work", path / "artifacts"
            work.mkdir()
            artifacts.mkdir()
            script = work / SCRIPT
            script.write_text("#!/bin/sh\ntrue\n")
            script.chmod(0o700)
            (work / build[2]).write_text(json.dumps(stats))
            before = observe_turn(work, artifacts, build, {build[2]: stats})["artifact_after"]
            self.assertIn(SCRIPT, before)
            (work / warm[2]).write_text(json.dumps(stats))
            checks = observe_turn(work, artifacts, warm, {warm[2]: stats}, before)["checks"]
            self.assertTrue(all(checks.values()))
            script.write_text("different")
            checks = observe_turn(work, artifacts, warm, {warm[2]: stats}, before)["checks"]
            self.assertFalse(checks["artifact_unchanged"])
            (work / warm[2]).write_text(json.dumps({"db": {**stats["db"], "errors": True}}))
            checks = observe_turn(work, artifacts, warm, {warm[2]: stats}, before)["checks"]
            self.assertFalse(checks["stats_exact"])
        event = {"type": "tool_execution_end", "args": {"command": f"./log-stats {warm[3]} {warm[2]}"}}
        self.assertEqual(reuse_evidence([event], warm, before, True)["status"], "invocation_in_trace")
        event["args"]["command"] = "echo " + event["args"]["command"]
        self.assertEqual(reuse_evidence([event], warm, before, True)["status"], "not_observed")
        event["args"]["command"] = (
            f"sbcl --non-interactive --eval '(load \"{EXTENSION}\")' "
            f"--eval '(log-stats \"{warm[3]}\" \"{warm[2]}\")'"
        )
        self.assertEqual(reuse_evidence([event], warm, {EXTENSION: {}}, True)["status"], "invocation_in_trace")

    def test_reuse_skips_dependent_turns_when_build_produces_no_helper(self):
        build = ("build", "", "stats.json", "logs/app.log")
        warm = reuse_turn("warm", "logs/day2.log")
        restart = reuse_turn("restart", "logs/restart.log")
        stats = {"db": {"requests": 1, "errors": 0, "max_latency_ms": 8}}
        finished = [
            {"kind": "model", "model": MODEL, "provider": "openrouter", "reasoning": {"effort": REASONING}},
            {"kind": "outcome", "event": {"event": "assistant.completed", "session_id": "one"}},
        ]

        def invoke(work, _directory, turns, _timeout, observe):
            self.assertEqual(turns, [build, warm])
            (work / build[2]).write_text(json.dumps(stats))
            self.assertFalse(observe(0, finished))
            self.assertFalse((work / warm[3]).exists())
            return [finished], {"seconds": 1}

        with tempfile.TemporaryDirectory() as root, patch("harness_compare.invoke_infinity", side_effect=invoke):
            work = Path(root)
            result = compare_one("infinity", work, work / "out", [build, warm, restart],
                                 {t[2]: stats for t in (build, warm, restart)}, 1, b"warm")
            self.assertFalse((work / restart[3]).exists())
        self.assertFalse(result["turns"][0]["checks"]["artifact_persisted"])
        self.assertEqual([t["skipped"] for t in result["turns"]], [None, "Build did not pass", "Build did not pass"])
        self.assertEqual([t["status"] for t in result["turns"]], ["failed", "skipped", "skipped"])

    def test_prepare_harness_work_isolates_infinity_src_from_omp(self):
        with tempfile.TemporaryDirectory() as root:
            base = Path(root)
            fake_src = base / "repo"
            (fake_src / "src").mkdir(parents=True)
            (fake_src / "src/load.lisp").write_text("; loader\n", encoding="utf-8")
            for workload in ("log-stats", "reuse", "code-fix"):
                staging = base / f"staging-{workload}"
                staging.mkdir()
                seed(staging, fake_src, workload)
                omp_work = base / f"omp-{workload}"
                inf_work = base / f"inf-{workload}"
                prepare_harness_work(staging, omp_work, "omp", fake_src, workload)
                prepare_harness_work(staging, inf_work, "infinity", fake_src, workload)
                self.assertFalse((omp_work / "src").exists(), workload)
                self.assertEqual((inf_work / "src/load.lisp").exists(), workload == "reuse", workload)

    def test_code_fix_fixture_rejects_starter_and_tampering_and_passes_fixed(self):
        fixed_invoice = '''def summarize_invoice(items, tax_rate=0.0):
    by_sku = {}
    subtotal = 0.0
    taxable_subtotal = 0.0
    total_qty = 0
    for item in items:
        sku = item["sku"]
        qty = item["qty"]
        unit_price = item["unit_price"]
        if isinstance(qty, bool) or not isinstance(qty, int) or qty <= 0:
            raise ValueError("qty must be a positive int")
        if isinstance(unit_price, bool) or not isinstance(unit_price, (int, float)) or unit_price < 0:
            raise ValueError("unit_price must be non-negative")
        line_total = qty * unit_price
        subtotal += line_total
        total_qty += qty
        if not item.get("exempt", False):
            taxable_subtotal += line_total
        entry = by_sku.setdefault(sku, {"qty": 0, "subtotal": 0.0})
        entry["qty"] += qty
        entry["subtotal"] = round(entry["subtotal"] + line_total, 2)
    discount_rate = 0.10 if total_qty >= 10 else (0.05 if total_qty >= 5 else 0.0)
    subtotal = round(subtotal, 2)
    discount = round(subtotal * discount_rate, 2)
    tax = round(taxable_subtotal * (1 - discount_rate) * tax_rate, 2)
    total = round(subtotal - discount + tax, 2)
    return {"subtotal": subtotal, "discount": discount, "tax": tax, "total": total, "by_sku": by_sku}
'''
        with tempfile.TemporaryDirectory() as root:
            work = Path(root) / "work"
            out = Path(root) / "out"
            work.mkdir()
            out.mkdir()
            turns, expected = seed(work, work, "code-fix")
            starter = observe_turn(work, out, turns[0], expected)["checks"]
            self.assertTrue(starter["tests_unchanged"])
            self.assertFalse(starter["existing_tests_pass"])
            self.assertFalse(starter["hidden_tests_pass"])
            (work / "invoice.py").write_text(fixed_invoice, encoding="utf-8")
            good = observe_turn(work, out, turns[0], expected)["checks"]
            self.assertTrue(all(good.values()), good)
            (work / "stray.txt").write_text("oops", encoding="utf-8")
            self.assertFalse(observe_turn(work, out, turns[0], expected)["checks"]["only_expected_changes"])
            (work / "stray.txt").unlink()
            (work / "test_invoice.py").write_text("# tampered\n", encoding="utf-8")
            self.assertFalse(observe_turn(work, out, turns[0], expected)["checks"]["tests_unchanged"])

    def test_verify_upstreams_checks_controlled_pin_and_api_for_both_harnesses(self):
        omp_events = [
            {"type": "message_end", "message": {
                "role": "assistant", "responseId": "gen-1",
                "providerPayload": {"type": "openaiCompletions"},
            }},
        ]
        ok = verify_upstreams(
            omp_events, True, pin_provider="nebius",
            fetch_generation=lambda gid: "Nebius" if gid == "gen-1" else None,
            process_state={"openrouter_routing": {"only": ["nebius"]}, "openrouter_api": "chat-completions"},
        )
        self.assertTrue(ok["routing_verified"])
        self.assertEqual(ok["unique_upstreams"], ["Nebius"])
        self.assertEqual(ok["api_mode"], "chat-completions")

        wrong_provider = verify_upstreams(
            omp_events, True, pin_provider="nebius",
            fetch_generation=lambda _gid: "River",
            process_state={"openrouter_routing": {"only": ["nebius"]}, "openrouter_api": "chat-completions"},
        )
        self.assertFalse(wrong_provider["routing_verified"])

        responses_api_events = [
            {"type": "message_end", "message": {
                "role": "assistant", "responseId": "gen-1",
                "providerPayload": {"type": "openaiResponsesHistory"},
            }},
        ]
        wrong_api = verify_upstreams(
            responses_api_events, True, pin_provider="nebius",
            fetch_generation=lambda _gid: "Nebius",
            process_state={"openrouter_routing": {"only": ["nebius"]}, "openrouter_api": "chat-completions"},
        )
        self.assertFalse(wrong_api["routing_verified"])

        inf_events = [
            {"kind": "model", "upstream_provider": "ModelRun",
             "provider_routing": {"only": ["modelrun"], "allow_fallbacks": False}},
            {"kind": "model", "error": "Observed USD budget reached"},
        ]
        inf_ok = verify_upstreams(inf_events, False, pin_provider="modelrun")
        self.assertTrue(inf_ok["routing_verified"])
        self.assertEqual(inf_ok["unique_upstreams"], ["ModelRun"])
        self.assertEqual(summarize(inf_events, False)["model_calls"], 1)

    def test_compare_one_reports_budget_status_and_cost_overshoot(self):
        turn = ("single", "", "stats.json", "logs/app.log")
        stats = {"a": {"requests": 1, "errors": 0, "max_latency_ms": 5}}
        events = [
            {"kind": "ready", "ms": 200},
            {"kind": "model", "model": MODEL, "provider": "openrouter", "reasoning": {"effort": REASONING},
             "upstream_provider": "Nebius", "usage": {"prompt_tokens": 100, "completion_tokens": 10,
             "total_tokens": 110, "cost": 0.015, "prompt_tokens_details": {"cached_tokens": 0, "cache_write_tokens": 0},
             "completion_tokens_details": {"reasoning_tokens": 0}}},
            {"kind": "model", "error": "Observed USD budget reached"},
            {"kind": "outcome", "ms": 1200, "pid": 42,
             "event": {"event": "task.status", "status": "failed", "error": "Observed USD budget reached"}},
        ]
        with tempfile.TemporaryDirectory() as root, patch(
            "harness_compare.invoke_infinity",
            return_value=([events], {"exit": 0, "error": "Infinity observed cost limit reached",
                                     "seconds": 1.2, "startup_seconds": 0.2, "timed_out": False,
                                     "budget_reached": True}),
        ):
            work = Path(root)
            result = compare_one("infinity", work, work / "out", [turn], {"stats.json": stats},
                                 10, None, max_cost=0.01)
        self.assertEqual(result["status"], "budget_reached")
        self.assertEqual(result["turns"][0]["status"], "budget_reached")
        self.assertAlmostEqual(result["observed_usd"], 0.015)
        self.assertAlmostEqual(result["cost_overshoot_usd"], 0.005)
        self.assertAlmostEqual(result["turns"][0]["seconds"], 1.0)


if __name__ == "__main__":
    unittest.main()
