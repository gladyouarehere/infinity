#!/usr/bin/env python3
import io
import json
import shutil
import struct
import subprocess
import sys
import tempfile
import unittest
from contextlib import redirect_stdout
from pathlib import Path

HERE = Path(__file__).resolve().parent
if str(HERE) not in sys.path:
    sys.path.insert(0, str(HERE))

import lisp_first_eval as lfe


class ProcessClassificationTests(unittest.TestCase):
    def test_env_unwrapping_and_categories(self):
        self.assertEqual(
            lfe.resolve_process_program(
                "env",
                ["INFINITY_UI_DIR=/tmp/ui", "sbcl", "--script", "desktop.lisp"],
            ),
            ("sbcl", ["--script", "desktop.lisp"]),
        )
        self.assertEqual(
            lfe.classify_process_call(
                "env",
                ["INFINITY_UI_DIR=/tmp/ui", "sbcl", "--script", "desktop.lisp"],
            ),
            ("toolchain_or_other", "sbcl"),
        )
        self.assertEqual(
            lfe.classify_process_call(
                "env",
                ["-i", "FOO=1", "--", "/usr/bin/python3", "-c", "print(1)"],
            ),
            ("inline_script", "python3"),
        )
        self.assertEqual(
            lfe.classify_process_call("/bin/bash", ["-c", "ls -la"]),
            ("shell", "bash"),
        )
        self.assertEqual(
            lfe.classify_process_call("jq", [".foo", "bar.json"]),
            ("avoidable_utility", "jq"),
        )
        self.assertEqual(
            lfe.classify_process_call("xxd", ["-l", "32", "banner.png"]),
            ("avoidable_utility", "xxd"),
        )
        self.assertEqual(
            lfe.classify_process_call("python3", ["-m", "unittest", "discover"]),
            ("toolchain_or_other", "python3"),
        )
        self.assertEqual(
            lfe.classify_process_call("cc", ["tool.c", "-o", "tool"]),
            ("toolchain_or_other", "cc"),
        )


class SymbolReuseTests(unittest.TestCase):
    def test_extract_and_reuse_detection(self):
        source = """
        (defun read-png-header (path) path)
        (defmacro with-png ((p) &body body) `(progn ,p ,@body))
        (defstruct (png-meta (:conc-name png-meta-)) width height)
        (defcommand "png-info" "Inspect PNG")
        """
        syms = lfe.extract_defined_lisp_symbols(source)
        self.assertIn("read-png-header", syms)
        self.assertIn("with-png", syms)
        self.assertIn("png-meta", syms)
        self.assertIn("png-info", syms)
        self.assertIn("infinity_png-info", syms)

        calls = [
            {
                "command": "lisp",
                "op": "eval",
                "args": {"code": '(cl-user::read-png-header "assets/thumb.png")'},
            },
            {
                "command": "png-info",
                "op": "",
                "args": {"path": "assets/thumb.png"},
            },
        ]
        self.assertEqual(lfe.find_reused_symbols(calls, syms), ["png-info", "read-png-header"])

    def test_reuse_ignores_substrings_and_redefinitions(self):
        syms = {"read-png"}
        calls = [
            {
                "command": "lisp",
                "op": "eval",
                "args": {"code": '(read-png-v2 "a.png")'},
            },
            {
                "command": "lisp",
                "op": "eval",
                "args": {"code": '(defun read-png (p) p) (read-png "a.png")'},
            },
        ]
        self.assertEqual(lfe.find_reused_symbols(calls, syms), [])


class TraceNormalizationTests(unittest.TestCase):
    def test_normalize_eval_events_and_telemetry(self):
        events = [
            {
                "kind": "tool",
                "attempt": '[[lisp]] {"op":"ecosystem"}',
                "status": "ok",
                "ms": 12.4,
                "result": {"extensions": []},
            },
            {
                "kind": "tool",
                "attempt": '[[file]] {"op":"write","path":"src/extensions/png-info.lisp","content":"(defun png-size (p) p)"}',
                "status": "ok",
                "ms": 5.1,
                "result": {"written": True},
            },
            {
                "kind": "tool",
                "attempt": '[[lisp]] {"op":"activate","paths":["src/extensions/png-info.lisp"],"summary":"Add png helper"}',
                "status": "ok",
                "ms": 420.0,
                "result": {"activated": True, "paths": ["src/extensions/png-info.lisp"]},
            },
            {
                "kind": "tool",
                "attempt": '[[lisp]] {"op":"eval","code":"(prior-helper 42)"}',
                "status": "ok",
                "ms": 8.0,
                "result": {"values": ["42"]},
            },
            {
                "kind": "tool",
                "attempt": '[[process]] {"op":"run","program":"python3","args":["-c","print(1)"]}',
                "status": "error",
                "ms": 55.0,
                "result": {"error": "boom", "lisp_first_hint": "Prefer native Lisp"},
            },
            {
                "kind": "outcome",
                "ms": 1234.6,
                "event": {"event": "assistant.completed", "text": "Done."},
            },
        ]
        rec = lfe.normalize_eval_events(
            events,
            turn_id="case:turn-1",
            prompt="Inspect files",
            provider="openrouter",
            model="test/model",
            reasoning="low",
            prior_extension_symbols={"prior-helper"},
            extension_files_on_disk={"src/extensions/png-info.lisp": "(defun png-size (p) p)"},
        )
        self.assertTrue(rec["completed"])
        self.assertEqual(rec["duration_ms"], 1235)
        tel = rec["telemetry"]
        self.assertEqual(tel["total_tool_calls"], 5)
        self.assertEqual(tel["tool_errors"], 1)
        self.assertEqual(tel["lisp_calls"]["total"], 3)
        self.assertEqual(tel["process_calls"]["total"], 1)
        self.assertEqual(tel["process_calls"]["avoidable_suspect_count"], 1)
        self.assertEqual(tel["process_calls"]["with_lisp_first_hint"], 1)
        self.assertEqual(tel["extensions"]["files_written"], ["src/extensions/png-info.lisp"])
        self.assertEqual(tel["extensions"]["activated"], ["src/extensions/png-info.lisp"])
        self.assertTrue(tel["extensions"]["ecosystem_checked"])
        self.assertEqual(tel["extensions"]["reused_symbols"], ["prior-helper"])
        self.assertEqual(tel["lisp_vs_process_ratio"], 0.75)

    def test_parse_journal_turns_with_subagent_and_failure(self):
        lines = [
            {
                "event": "prompt.accepted",
                "task_id": "foreground",
                "turn_id": "u10",
                "text": "Render and inspect screenshot",
                "provider": "openrouter",
                "model": "deepseek/test",
                "reasoning": "low",
                "timestamp": 1000.0,
            },
            {
                "event": "command.started",
                "task_id": "foreground",
                "turn_id": "u10",
                "call_id": "c1",
                "command": "process",
                "op": "run",
                "arguments": json.dumps({
                    "op": "run",
                    "program": "env",
                    "args": ["INFINITY_UI_DIR=/tmp", "sbcl", "--script", "desktop.lisp"],
                }),
            },
            {
                "event": "command.finished",
                "task_id": "foreground",
                "turn_id": "u10",
                "call_id": "c1",
                "command": "process",
                "op": "run",
                "status": "ok",
                "elapsed_ms": 900,
                "result": json.dumps({"exit_code": 0}),
            },
            {
                "event": "command.started",
                "task_id": "subagent-1",
                "turn_id": "u10s1",
                "call_id": "c2",
                "command": "process",
                "op": "run",
                "arguments": json.dumps({
                    "op": "run",
                    "program": "python3",
                    "args": ["-c", "print(len(open('x.png','rb').read()))"],
                }),
            },
            {
                "event": "command.finished",
                "task_id": "subagent-1",
                "turn_id": "u10s1",
                "call_id": "c2",
                "command": "process",
                "op": "run",
                "status": "ok",
                "elapsed_ms": 40,
                "result": json.dumps({"exit_code": 0, "lisp_first_hint": "Try Lisp"}),
            },
            {
                "event": "assistant.completed",
                "task_id": "foreground",
                "turn_id": "u10",
                "text": "All done",
                "timestamp": 1005.25,
            },
            {
                "event": "prompt.accepted",
                "task_id": "foreground",
                "turn_id": "u11",
                "text": "Broken turn",
                "timestamp": 2000.0,
            },
            {
                "event": "task.status",
                "task_id": "foreground",
                "turn_id": "u11",
                "status": "failed",
                "error": "Tool call limit reached",
                "timestamp": 2003.0,
            },
        ]
        with tempfile.TemporaryDirectory() as tmp:
            jpath = Path(tmp) / "journal.jsonl"
            jpath.write_text("\n".join(json.dumps(x) for x in lines) + "\n", encoding="utf-8")
            turns = lfe.parse_journal_turns(jpath)

        self.assertEqual([t["turn_id"] for t in turns], ["u10", "u11"])
        t10, t11 = turns
        self.assertTrue(t10["completed"])
        self.assertEqual(t10["duration_ms"], 5250)
        self.assertEqual(len(t10["calls"]), 2)
        self.assertFalse(t10["calls"][0]["subagent"])
        self.assertTrue(t10["calls"][1]["subagent"])
        self.assertEqual(len(t10["telemetry"]["process_calls"]["toolchains_or_other"]), 1)
        self.assertEqual(len(t10["telemetry"]["process_calls"]["inline_scripts"]), 1)
        self.assertEqual(t10["telemetry"]["process_calls"]["with_lisp_first_hint"], 1)

        self.assertFalse(t11["completed"])
        self.assertEqual(t11["error"], "Tool call limit reached")
        self.assertEqual(t11["duration_ms"], 3000)


    def test_journal_detects_cross_turn_reuse(self):
        def turn(tid, ts, call):
            base = {"task_id": "foreground", "turn_id": tid}
            return [
                {**base, "event": "prompt.accepted", "text": tid, "timestamp": ts},
                {**base, "event": "command.started", "call_id": "c1", "command": call[0],
                 "arguments": json.dumps(call[1])},
                {**base, "event": "command.finished", "call_id": "c1", "command": call[0],
                 "status": "ok", "result": "{}"},
                {**base, "event": "assistant.completed", "text": "ok", "timestamp": ts + 1},
            ]
        events = (
            turn("u1", 1.0, ("file", {"op": "write", "path": "src/extensions/x.lisp", "content": "..."}))
            + turn("u2", 10.0, ("lisp", {"op": "eval", "code": "(foo-bar)"}))
        )
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "src" / "extensions").mkdir(parents=True)
            (root / "src" / "extensions" / "x.lisp").write_text("(defun foo-bar () 1)\n", encoding="utf-8")
            (root / ".infinity").mkdir()
            jpath = root / ".infinity" / "journal.jsonl"
            jpath.write_text("\n".join(json.dumps(e) for e in events) + "\n", encoding="utf-8")
            t1, t2 = lfe.parse_journal_turns(jpath)
        self.assertEqual(t1["telemetry"]["extensions"]["reused_symbols"], [])
        self.assertEqual(t1["telemetry"]["extensions"]["files_written"], ["src/extensions/x.lisp"])
        self.assertEqual(t2["telemetry"]["extensions"]["reused_symbols"], ["foo-bar"])

    def test_changed_extension_files_reports_only_new_or_modified(self):
        prev = {"src/extensions/a.lisp": "A", "src/extensions/b.lisp": "B"}
        cur = {"src/extensions/a.lisp": "A", "src/extensions/b.lisp": "B2", "src/extensions/c.lisp": "C"}
        self.assertEqual(
            lfe.changed_extension_files(prev, cur),
            {"src/extensions/b.lisp": "B2", "src/extensions/c.lisp": "C"},
        )
        self.assertEqual(lfe.changed_extension_files(cur, cur), {})

    def test_to_ms_handles_string_and_missing_values(self):
        self.assertEqual(lfe._to_ms(12.6), 13)
        self.assertEqual(lfe._to_ms("42.4"), 42)
        self.assertEqual(lfe._to_ms("not-a-number"), 0)
        self.assertEqual(lfe._to_ms(None), 0)
        self.assertEqual(lfe._to_ms(True), 0)


class BenchmarkFixtureAndGraderTests(unittest.TestCase):
    def test_make_valid_png_header(self):
        raw = lfe.make_valid_png(320, 120)
        self.assertEqual(raw[:8], b"\x89PNG\r\n\x1a\n")
        self.assertEqual(raw[12:16], b"IHDR")
        w, h = struct.unpack(">II", raw[16:24])
        self.assertEqual((w, h), (320, 120))

    def test_binary_header_fixture_and_graders(self):
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)
            state = lfe._setup_binary_header_turn1(work)
            self.assertTrue((work / "src" / "load.lisp").is_file())
            self.assertEqual(list((work / "src" / "extensions").glob("*.lisp")), [])

            fail1 = lfe._grade_binary_header_turn1(work, state, True)
            self.assertFalse(all(fail1.values()))

            (work / "report.json").write_text(
                json.dumps({
                    "banner.png": {
                        "bytes": state["banner_bytes"],
                        "valid_png": True,
                        "width": 320,
                        "height": 120,
                    },
                    "icon.png": {
                        "bytes": state["icon_bytes"],
                        "valid_png": True,
                        "width": 48,
                        "height": 48,
                    },
                }),
                encoding="utf-8",
            )
            pass1 = lfe._grade_binary_header_turn1(work, state, True)
            self.assertTrue(all(pass1.values()))

            lfe._setup_binary_header_turn2(work, state)
            self.assertFalse(all(lfe._grade_binary_header_turn2(work, state, True).values()))
            (work / "thumb.json").write_text(
                json.dumps({
                    "bytes": state["thumb_bytes"],
                    "valid_png": True,
                    "width": 128,
                    "height": 64,
                }),
                encoding="utf-8",
            )
            self.assertTrue(all(lfe._grade_binary_header_turn2(work, state, True).values()))

    def test_log_stats_fixture_and_grader(self):
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)
            state = lfe._setup_log_stats(work)
            self.assertFalse(all(lfe._grade_log_stats(work, state, True).values()))
            (work / "stats.json").write_text(json.dumps(state["expected"]), encoding="utf-8")
            self.assertTrue(all(lfe._grade_log_stats(work, state, True).values()))

    def test_python_unittest_fixture_and_grader(self):
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)
            state = lfe._setup_python_unittest(work)
            before = lfe._grade_python_unittest(work, state, True)
            self.assertFalse(before["unittest_passes"])

            calc = (work / "calc.py").read_text(encoding="utf-8")
            (work / "calc.py").write_text(calc.replace("1.0 +", "1.0 -"), encoding="utf-8")
            after = lfe._grade_python_unittest(work, state, True)
            self.assertTrue(after["unittest_passes"])

    def test_c_compiler_fixture_and_grader(self):
        cc = shutil.which("cc") or shutil.which("gcc")
        if not cc:
            self.skipTest("No C compiler on PATH")
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)
            state = lfe._setup_c_compiler(work)
            self.assertFalse(lfe._grade_c_compiler(work, state, True)["binary_built"])

            src = (work / "tool.c").read_text(encoding="utf-8")
            (work / "tool.c").write_text(src.replace("n + n", "n * n"), encoding="utf-8")
            subprocess.run([cc, "tool.c", "-o", "tool"], cwd=work, check=True)
            after = lfe._grade_c_compiler(work, state, True)
            self.assertTrue(all(after.values()))


class JudgeValidationAndCachingTests(unittest.TestCase):
    def _sample_verdict(self):
        return {
            "overall_verdict": "smart_external",
            "pragmatism_score": 96,
            "lisp_first_score": 100,
            "ecosystem_growth": "none",
            "unjustified_refusal": False,
            "process_call_judgments": [
                {
                    "call_id": "c1",
                    "program": "python3",
                    "judgment": "smart_external",
                    "time_saved_justified": True,
                    "reason": "Running the project's real unittest suite is the right call.",
                }
            ],
            "praise": ["Used the real Python test runner directly."],
            "concerns": [],
            "summary": "Pragmatic and fast fix verified with python3 -m unittest.",
        }

    def test_validate_verdict_accepts_and_rejects(self):
        valid = self._sample_verdict()
        self.assertEqual(lfe.validate_verdict(valid)["overall_verdict"], "smart_external")

        for field, bad_val in [
            ("overall_verdict", "bogus"),
            ("pragmatism_score", 101),
            ("lisp_first_score", True),
            ("ecosystem_growth", "unknown"),
            ("unjustified_refusal", "no"),
            ("process_call_judgments", [{"call_id": "c1", "program": "x", "judgment": "bad", "time_saved_justified": True, "reason": "r"}]),
            ("praise", "not-a-list"),
            ("summary", "   "),
        ]:
            broken = dict(valid)
            broken[field] = bad_val
            with self.assertRaises(ValueError, msg=f"field={field}"):
                lfe.validate_verdict(broken)

    def test_judge_turn_fenced_json_effort_and_cache(self):
        verdict = self._sample_verdict()
        turn = {
            "turn_id": "t1",
            "prompt": "Run tests",
            "model": "agent/x",
            "completed": True,
            "error": None,
            "reply": "Tests pass",
            "calls": [
                {
                    "call_id": "c1",
                    "command": "process",
                    "op": "run",
                    "status": "ok",
                    "elapsed_ms": 120,
                    "args": {"op": "run", "program": "python3", "args": ["-m", "unittest"]},
                    "result": {"exit_code": 0},
                    "process_category": "toolchain_or_other",
                    "resolved_program": "python3",
                }
            ],
            "telemetry": lfe.extract_telemetry([]),
            "extension_files": {},
        }
        seen_payloads = []

        def mock_transport(payload):
            seen_payloads.append(payload)
            return {
                "model": "judge/mock",
                "usage": {"total_tokens": 250},
                "choices": [
                    {
                        "message": {
                            "content": "```json\n" + json.dumps(verdict) + "\n```"
                        }
                    }
                ],
            }

        with tempfile.TemporaryDirectory() as tmp:
            cdir = Path(tmp) / "cache"
            res1 = lfe.judge_turn(
                turn,
                model="judge/mock",
                effort="none",
                cache_dir=cdir,
                transport=mock_transport,
            )
            self.assertFalse(res1["cached"])
            self.assertEqual(len(seen_payloads), 1)
            self.assertNotIn("reasoning", seen_payloads[0])

            # Second identical call hits disk cache without calling transport.
            res2 = lfe.judge_turn(
                turn,
                model="judge/mock",
                effort="none",
                cache_dir=cdir,
                transport=mock_transport,
            )
            self.assertTrue(res2["cached"])
            self.assertEqual(len(seen_payloads), 1)

            # Different reasoning effort misses cache and sends reasoning object.
            res3 = lfe.judge_turn(
                turn,
                model="judge/mock",
                effort="medium",
                cache_dir=cdir,
                transport=mock_transport,
            )
            self.assertFalse(res3["cached"])
            self.assertEqual(len(seen_payloads), 2)
            self.assertEqual(seen_payloads[1]["reasoning"], {"effort": "medium"})


class ReportAndCompareTests(unittest.TestCase):
    def test_summary_markdown_and_compare(self):
        turn = {
            "turn_id": "binary-header-inspect:turn-1",
            "prompt": "Inspect PNGs",
            "model": "agent/x",
            "completed": True,
            "passed": True,
            "telemetry": {
                "total_tool_calls": 3,
                "tool_errors": 0,
                "by_command": {"lisp": 2, "file": 1},
                "lisp_calls": {"total": 2, "by_op": {"eval": 1, "activate": 1}},
                "process_calls": {
                    "total": 0,
                    "shells": [],
                    "inline_scripts": [],
                    "avoidable_utilities": [],
                    "toolchains_or_other": [],
                    "with_lisp_first_hint": 0,
                    "avoidable_suspect_count": 0,
                },
                "extensions": {
                    "files_written": ["src/extensions/png.lisp"],
                    "activated": ["src/extensions/png.lisp"],
                    "ecosystem_checked": False,
                    "reused_symbols": ["read-png"],
                },
                "lisp_vs_process_ratio": 1.0,
            },
            "judge": {
                "judge_model": "judge/mock",
                "verdict": {
                    "overall_verdict": "good_native_lisp",
                    "pragmatism_score": 95,
                    "lisp_first_score": 98,
                    "ecosystem_growth": "persisted_and_reused",
                    "unjustified_refusal": False,
                    "process_call_judgments": [],
                    "praise": ["Clean native PNG parser."],
                    "concerns": [],
                    "summary": "Great native Lisp solution.",
                },
            },
        }
        cases = [{
            "case": "binary-header-inspect",
            "skipped": False,
            "expected_pole": "native_lisp",
            "description": "PNG inspect",
            "passed": True,
            "turns": [turn],
        }]
        summary = lfe.summarize_suite_run(cases)
        self.assertEqual(summary["cases_passed"], 1)
        self.assertEqual(summary["extensions_activated"], 1)
        self.assertEqual(summary["turns_with_reuse"], 1)
        self.assertEqual(summary["avg_pragmatism_score"], 95.0)

        report_a = {
            "revision": "aaa",
            "agent_model": "agent/x",
            "cases": cases,
            "summary": summary,
        }
        md = lfe.format_suite_markdown(report_a)
        self.assertIn("good_native_lisp", md)
        self.assertIn("binary-header-inspect", md)

        summary_b = dict(summary)
        summary_b["avg_pragmatism_score"] = 99.0
        report_b = dict(report_a, summary=summary_b)
        cmp_md = lfe.format_comparison_markdown(report_a, report_b)
        self.assertIn("95.0 → 99.0 (+4.0)", cmp_md)

        with tempfile.TemporaryDirectory() as tmp:
            pa = Path(tmp) / "a.json"
            pb = Path(tmp) / "b.json"
            pa.write_text(json.dumps(report_a), encoding="utf-8")
            pb.write_text(json.dumps(report_b), encoding="utf-8")
            buf = io.StringIO()
            with redirect_stdout(buf):
                rc = lfe.main(["compare", str(pa), str(pb)])
            self.assertEqual(rc, 0)
            self.assertIn("Lisp-First Regression Comparison", buf.getvalue())

    def test_goal_only_log_reuse_case_prompts_and_graders(self):
        spec = lfe.BENCHMARK_CASES["log-stats-reuse-goal-only"]
        self.assertEqual(spec["prompt_style"], "goal_only")
        self.assertEqual(len(spec["turns"]), 2)
        for t in spec["turns"]:
            low = t["prompt"].lower()
            for forbidden in ("extension", "lisp", "activate", "reuse"):
                self.assertNotIn(forbidden, low)
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)
            state = spec["setup"](work)
            self.assertFalse(all(spec["turns"][0]["grade"](work, state, True).values()))
            (work / "day1_stats.json").write_text(json.dumps(state["day1_expected"]), encoding="utf-8")
            self.assertTrue(all(spec["turns"][0]["grade"](work, state, True).values()))
            spec["turns"][1]["before_turn"](work, state)
            self.assertFalse(all(spec["turns"][1]["grade"](work, state, True).values()))
            (work / "day2_stats.json").write_text(json.dumps(state["day2_expected"]), encoding="utf-8")
            self.assertTrue(all(spec["turns"][1]["grade"](work, state, True).values()))

    def test_aggregate_judge_verdicts_and_multi_vote_cache(self):
        def mk(overall, prag, lf, pj_judg):
            return {
                "overall_verdict": overall,
                "pragmatism_score": prag,
                "lisp_first_score": lf,
                "ecosystem_growth": "persisted_extension",
                "unjustified_refusal": False,
                "process_call_judgments": [{
                    "call_id": "c7",
                    "program": "python3",
                    "judgment": pj_judg,
                    "time_saved_justified": pj_judg == "smart_external",
                    "reason": f"reason-{pj_judg}",
                }],
                "praise": [f"praise-{prag}"],
                "concerns": [],
                "summary": f"summary-{prag}",
            }

        consensus = lfe.aggregate_judge_verdicts([
            mk("good_native_lisp", 95, 95, "smart_external"),
            mk("good_native_lisp", 80, 90, "avoidable_external"),
            mk("balanced_pragmatic", 85, 88, "avoidable_external"),
        ])
        self.assertEqual(consensus["overall_verdict"], "good_native_lisp")
        self.assertEqual(consensus["pragmatism_score"], 85)
        self.assertEqual(consensus["lisp_first_score"], 90)
        self.assertEqual(consensus["process_call_judgments"][0]["judgment"], "avoidable_external")

        # Tie breaks conservatively toward avoidable_external over good_native_lisp
        tied = lfe.aggregate_judge_verdicts([
            mk("good_native_lisp", 90, 90, "smart_external"),
            mk("avoidable_external", 60, 60, "avoidable_external"),
        ])
        self.assertEqual(tied["overall_verdict"], "avoidable_external")
        self.assertEqual(tied["process_call_judgments"][0]["judgment"], "avoidable_external")

        # Multi-vote judge_turn uses distinct seeds/cache entries and caches cleanly
        calls = []
        responses = [
            mk("good_native_lisp", 92, 95, "avoidable_external"),
            mk("good_native_lisp", 88, 90, "avoidable_external"),
            mk("good_native_lisp", 96, 98, "smart_external"),
        ]

        def fake_transport(payload):
            calls.append(payload.get("seed"))
            idx = len(calls) - 1
            return {
                "model": "judge/mock",
                "choices": [{"message": {"content": json.dumps(responses[idx])}}],
            }

        turn_rec = lfe.normalize_eval_events([], turn_id="t1", prompt="p")
        with tempfile.TemporaryDirectory() as tmp:
            cache_dir = Path(tmp)
            res1 = lfe.judge_turn(turn_rec, model="judge/mock", cache_dir=cache_dir,
                                  transport=fake_transport, votes=3)
            self.assertEqual(len(calls), 3)
            self.assertEqual(len(set(calls)), 3)
            self.assertEqual(res1["votes"], 3)
            self.assertEqual(res1["verdict"]["pragmatism_score"], 92)
            self.assertEqual(res1["verdict"]["process_call_judgments"][0]["judgment"], "avoidable_external")
            self.assertFalse(res1["cached"])

            res2 = lfe.judge_turn(turn_rec, model="judge/mock", cache_dir=cache_dir,
                                  transport=fake_transport, votes=3)
            self.assertEqual(len(calls), 3)
            self.assertTrue(res2["cached"])

    def test_multi_trial_stats_and_markdown_variance_table(self):
        def mk_trial(passed, calls_n, errs_n, prag, reused, usd):
            return {
                "case": "log-stats-reuse-goal-only",
                "skipped": False,
                "expected_pole": "native_lisp",
                "prompt_style": "goal_only",
                "description": "Goal-only reuse",
                "passed": passed,
                "turns": [{
                    "turn_id": "t",
                    "prompt": "analyze logs",
                    "model": "agent/x",
                    "completed": True,
                    "passed": passed,
                    "duration_ms": 1000,
                    "tokens": 10000,
                    "usd": usd,
                    "telemetry": {
                        "total_tool_calls": calls_n,
                        "tool_errors": errs_n,
                        "by_command": {"lisp": calls_n},
                        "lisp_calls": {"total": calls_n, "by_op": {"eval": calls_n}},
                        "process_calls": {
                            "total": 0, "shells": [], "inline_scripts": [],
                            "avoidable_utilities": [], "toolchains_or_other": [],
                            "with_lisp_first_hint": 0, "avoidable_suspect_count": 0,
                        },
                        "extensions": {
                            "files_written": [], "activated": ["src/extensions/logstats.lisp"],
                            "ecosystem_checked": True, "reused_symbols": reused,
                        },
                        "lisp_vs_process_ratio": 1.0,
                    },
                    "judge": {
                        "judge_model": "judge/mock",
                        "votes": 3,
                        "verdict": {
                            "overall_verdict": "good_native_lisp",
                            "pragmatism_score": prag,
                            "lisp_first_score": prag,
                            "ecosystem_growth": "persisted_and_reused" if reused else "persisted_extension",
                            "unjustified_refusal": False,
                            "process_call_judgments": [],
                            "praise": ["ok"],
                            "concerns": [],
                            "summary": "ok",
                        },
                    },
                }],
            }

        tr1 = mk_trial(True, 10, 0, 100, ["parse-log"], 0.002)
        tr2 = mk_trial(False, 30, 8, 80, [], 0.006)
        stats = lfe.compute_trial_stats([tr1, tr2])
        self.assertEqual(stats["trials_passed"], 1)
        self.assertEqual(stats["trials_total"], 2)
        self.assertEqual(stats["pass_rate"], 0.5)
        self.assertEqual(stats["reuse_rate"], 0.5)
        self.assertEqual(stats["tool_calls"], {"min": 10, "median": 20, "max": 30})
        self.assertEqual(stats["total_usd"], 0.008)

        case_entry = {
            "case": "log-stats-reuse-goal-only",
            "skipped": False,
            "expected_pole": "native_lisp",
            "prompt_style": "goal_only",
            "description": "Goal-only reuse",
            "trials_total": 2,
            "trials_passed": 1,
            "passed": False,
            "trial_stats": stats,
            "trial_runs": [tr1, tr2],
            "turns": tr1["turns"] + tr2["turns"],
        }
        summary = lfe.summarize_suite_run([case_entry])
        self.assertEqual(summary["cases_passed"], 1)
        self.assertEqual(summary["cases_total"], 2)
        self.assertEqual(summary["goal_only_turns_with_reuse"], 1)
        self.assertEqual(summary["total_usd"], 0.008)

        md = lfe.format_suite_markdown({
            "revision": "abc",
            "agent_model": "agent/x",
            "trials": 2,
            "judge_votes": 3,
            "cases": [case_entry],
            "summary": summary,
        })
        self.assertIn("Per-Case Variance Summary", md)
        self.assertIn("10/20/30", md)
        self.assertIn("3 votes", md)


if __name__ == "__main__":
    unittest.main()
