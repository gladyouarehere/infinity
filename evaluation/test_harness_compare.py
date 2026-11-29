import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

from harness_compare import (
    EXTENSION, MODEL, REASONING, SCRIPT, compare_one, observe_turn, reuse_evidence,
    reuse_turn, split_infinity, summarize,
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


if __name__ == "__main__":
    unittest.main()
