import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

if __package__:
    from . import anthropic_compare as bench
else:
    import anthropic_compare as bench


class AnthropicCompareTests(unittest.TestCase):
    def test_comparison_preserves_a_failed_pair_and_does_not_submit_another_turn(self):
        with tempfile.TemporaryDirectory() as root:
            root = Path(root)
            seed = root / "src"
            seed.mkdir()
            (seed / "load.lisp").write_text("; seed\n")
            log_inputs = []
            report = {"pairs": []}

            def omp(work, directory, turns, *args, **settings):
                log_inputs.append((work / "logs/app.log").read_text())
                _, expected = bench.log_fixture(14, 148)
                expected["lines_total"] = float(expected["lines_total"])
                (work / "stats.json").write_text(json.dumps(expected))
                return [[{"type": "message_end", "message": {"role": "assistant", "stopReason": "stop",
                                                               "provider": "anthropic", "model": bench.MODEL}},
                         {"type": "agent_end"}]], {"exit": 0, "seconds": 1}

            def infinity(work, directory, turns, *args, **settings):
                log_inputs.append((work / "logs/app.log").read_text())
                return [[]], {"exit": 0, "seconds": 1, "error": "Subscription quota reached"}

            with patch.object(bench, "invoke_omp", side_effect=omp), \
                    patch.object(bench, "invoke_infinity", side_effect=infinity), \
                    patch.object(bench.secrets, "randbits", return_value=14):
                with self.assertRaisesRegex(RuntimeError, "quota reached"):
                    bench.match(seed, root, {}, {}, report)
            self.assertEqual(log_inputs, [log_inputs[0], log_inputs[0]])
            self.assertIn("T14:02:27Z", log_inputs[0])
            [pair] = json.loads((root / "summary.json").read_text())["pairs"]
            self.assertFalse(pair["runs"]["omp"]["checks"]["stats_exact"])
            self.assertIsNone(pair["runs"]["omp"]["usd"])
            self.assertEqual(pair["runs"]["infinity"]["error"], "Subscription quota reached")

    def test_claude_reroute_is_not_forwarded_to_infinity(self):
        observer = Path(bench.__file__).with_name("observe-claude.py")
        init = {"type": "system", "subtype": "init", "model": bench.MODEL, "apiKeySource": "none"}
        reply = {"type": "assistant", "message": {"id": "1", "model": "wrong-model"}}
        stream = "\n".join(map(json.dumps, (init, reply))) + "\n"
        with tempfile.TemporaryDirectory() as directory:
            trace = Path(directory) / "trace"
            proc = subprocess.run([sys.executable, str(observer), "-c", f"print({stream!r}, end='')"],
                                  env={"BENCH_CLAUDE_BIN": sys.executable, "BENCH_CLAUDE_TRACE": str(trace),
                                       "BENCH_CLAUDE_MODEL": bench.MODEL}, capture_output=True, text=True, timeout=2)
            self.assertEqual(proc.returncode, 1)
            self.assertEqual(proc.stdout, json.dumps(init) + "\n")
            self.assertEqual(bench.read_events(trace)[-1]["model"], "wrong-model")
            self.assertIn("did not confirm the requested model", proc.stderr)

    def test_actual_claude_receipt_verifies_route_without_openrouter_metadata(self):
        events = [{"kind": "model", "provider": "claude", "model": bench.MODEL, "upstream_provider": None,
                   "reasoning": {"effort": bench.EFFORT}, "usage": None},
                  {"kind": "outcome", "event": {"event": "assistant.completed"}}]
        reply = {"kind": "assistant", "id": "msg_1", "model": bench.MODEL}
        trace = [{"kind": "init", "model": bench.MODEL, "key_source": "none"}, reply, reply,
                 {"kind": "result", "ok": True, "usage": {"prompt_tokens": 200, "cost": .002}}]
        row = bench.trial_report(events, {"exit": 0, "seconds": 3}, omp=False, claude=trace)
        self.assertTrue(row["verified_route"])
        self.assertIsNone(row["error"])
        self.assertEqual(row["model_calls"], 1)
        self.assertEqual(row["input_tokens"], 200)
        self.assertEqual(row["usd"], .002)
