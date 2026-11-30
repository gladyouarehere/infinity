import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

from harness_compare import (
    EXTENSION, MODEL, REASONING, SCRIPT, classify_turn_status, compare_one, observe_turn,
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
            (fake_src / "src/extensions").mkdir()
            (fake_src / "src/extensions/inherited.lisp").write_text("; inherited\n", encoding="utf-8")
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
                self.assertEqual((inf_work / "src/extensions/inherited.lisp").exists(), workload == "reuse")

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

    def test_verify_upstreams_checks_pin_and_never_counts_unobserved_calls_as_wrong(self):
        omp_events = [
            {"type": "message_end", "message": {
                "role": "assistant", "responseId": "gen-1",
                "providerPayload": {"type": "openaiCompletions"},
            }},
            {"type": "message_end", "message": {"role": "assistant", "responseId": "gen-2"}},
        ]
        state = {"openrouter_routing": {"only": ["nebius"]}, "openrouter_api": "chat-completions"}

        def verify(events, omp, lookup, **kw):
            return verify_upstreams(events, omp, pin_provider="nebius", lookup=lookup, delays=(), **kw)

        ok = verify(omp_events, True, lambda gid: ("Nebius", None), process_state=state)
        self.assertTrue(ok["routing_verified"])
        self.assertEqual(ok["unique_upstreams"], ["Nebius"])
        self.assertEqual(ok["api_mode"], "chat-completions")

        lagging = verify(omp_events, True, lambda gid: ("Nebius", None) if gid == "gen-1" else (None, "HTTP 404"),
                         process_state=state)
        self.assertIsNone(lagging["routing_verified"])
        self.assertEqual(lagging["routing_lookup_errors"], [{"id": "gen-2", "error": "HTTP 404"}])

        attempts = []

        def late(gid):
            attempts.append(gid)
            return ("Nebius", None) if len(attempts) > 2 else (None, "HTTP 404")

        retried = verify_upstreams(omp_events, True, pin_provider="nebius", lookup=late, delays=(0.0,),
                                   process_state=state)
        self.assertTrue(retried["routing_verified"])
        self.assertEqual(attempts, ["gen-1", "gen-2", "gen-1", "gen-2"])

        wrong_provider = verify(omp_events, True, lambda gid: ("River", None), process_state=state)
        self.assertFalse(wrong_provider["routing_verified"])

        responses_api_events = [{"type": "message_end", "message": {
            "role": "assistant", "responseId": "gen-1",
            "providerPayload": {"type": "openaiResponsesHistory"},
        }}]
        wrong_api = verify(responses_api_events, True, lambda gid: ("Nebius", None), process_state=state)
        self.assertFalse(wrong_api["routing_verified"])

        pinned = {"only": ["nebius"], "allow_fallbacks": False}
        inf_events = [
            {"kind": "model", "upstream_provider": "Nebius", "provider_routing": pinned},
            {"kind": "model", "provider_generation_id": "gen-9", "provider_routing": pinned},
            {"kind": "model", "error": "Observed USD budget reached"},
        ]
        looked_up = []
        inf_ok = verify(inf_events, False, lambda gid: looked_up.append(gid) or ("Nebius", None))
        self.assertTrue(inf_ok["routing_verified"])
        self.assertEqual(looked_up, ["gen-9"])
        self.assertEqual(summarize(inf_events, False)["model_calls"], 2)
        self.assertIsNone(verify(inf_events, False, None)["routing_verified"])

    def test_turn_status_separates_routing_doubt_from_task_failure(self):
        solved = {"stats_exact": True, "completed": True}
        self.assertEqual(classify_turn_status(solved, {}, None, None, True), "passed")
        self.assertEqual(classify_turn_status(solved, {}, None, None, None), "unverified")
        self.assertEqual(classify_turn_status(solved, {}, None, None, False), "routing_mismatch")
        self.assertEqual(classify_turn_status({**solved, "stats_exact": False}, {}, None, None, True), "failed")

    def test_file_tasks_require_exact_outputs_and_no_other_changes(self):
        with tempfile.TemporaryDirectory() as root:
            work, out = Path(root) / "work", Path(root) / "out"
            work.mkdir()
            out.mkdir()
            turns, expected = seed(work, work, "count-errors")

            def checks():
                return observe_turn(work, out, turns[0], expected)["checks"]

            self.assertFalse(checks()["expected_files_exact"])
            (work / "error-count.txt").write_text("4\n", encoding="utf-8")
            self.assertFalse(checks()["expected_files_exact"])
            (work / "error-count.txt").write_text("3\n", encoding="utf-8")
            self.assertTrue(all(checks().values()))
            (work / "count.py").write_text("print(3)\n", encoding="utf-8")
            self.assertFalse(checks()["only_expected_changes"])
            (work / "count.py").unlink()
            (work / "data/events.log").write_text("", encoding="utf-8")
            self.assertFalse(checks()["only_expected_changes"])

            work2 = Path(root) / "work2"
            work2.mkdir()
            turns, expected = seed(work2, work2, "set-retries")
            config = work2 / "config/services.ini"
            config.write_text(config.read_text().replace("retries = 3", "retries = 5"), encoding="utf-8")
            self.assertFalse(observe_turn(work2, out, turns[0], expected)["checks"]["expected_files_exact"])
            config.write_text(config.read_text().replace("retries = 5", "retries = 3", 1), encoding="utf-8")
            config.write_text(config.read_text().replace(
                "search.internal\nretries = 5", "search.internal\nretries = 3"), encoding="utf-8")
            self.assertTrue(all(observe_turn(work2, out, turns[0], expected)["checks"].values()))

    def test_repo_tasks_fail_as_seeded_and_pass_once_the_package_is_fixed(self):
        fixes = {
            "cart-discount": ("shop/pricing.py", "    return unit_cents - percent\n",
                              "    return unit_cents * (100 - percent) // 100\n"),
            "ledger-cents": ("ledger/parse.py", "int(float(amount) * 100)", "round(float(amount) * 100)"),
        }
        for task, (path, old, new) in fixes.items():
            with tempfile.TemporaryDirectory() as root:
                work, out = Path(root) / "work", Path(root) / "out"
                work.mkdir()
                out.mkdir()
                turns, expected = seed(work, work, task)
                self.assertFalse(observe_turn(work, out, turns[0], expected)["checks"]["existing_tests_pass"], task)
                source = work / path
                source.write_text(source.read_text().replace(old, new), encoding="utf-8")
                checks = observe_turn(work, out, turns[0], expected)["checks"]
                self.assertTrue(all(checks.values()), (task, checks))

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
