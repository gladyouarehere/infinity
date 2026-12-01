import json
from pathlib import Path
import tempfile
import unittest

import live


class LiveViewTests(unittest.TestCase):
    def test_evolution_keeps_hangs_distinct_from_organisms_stopped_after_growth(self):
        with tempfile.TemporaryDirectory() as temp:
            snapshot = {"phase": "retiring", "organisms": [{"id": "g1-a", "status": "hung"},
                                                            {"id": "g1-b", "status": "working"}]}
            view = live.evolution(temp, snapshot)
            self.assertEqual([body["status"] for body in view["organisms"]], ["hung", "stopped"])

    def test_feed_prices_only_matching_turns_and_keeps_reused_call_ids_separate(self):
        with tempfile.TemporaryDirectory() as temp:
            journal = Path(temp) / ".infinity" / "journal.jsonl"
            journal.parent.mkdir()
            events = [
                {"event": "model.usage", "turn_id": "u1", "usage": {"cost": .01}},
                {"event": "task.status", "turn_id": "u1", "status": "failed"},
                {"event": "command.started", "turn_id": "u2", "call_id": "c1"},
                {"event": "model.usage", "turn_id": "u2", "usage": {"cost": .03}},
                {"event": "assistant.completed", "turn_id": "u2", "text": "reply"},
                {"event": "model.usage", "turn_id": "u3", "usage": {"opencode": {"list_cost": .04}}},
                {"event": "command.started", "turn_id": "u3", "call_id": "c1"},
                {"event": "command.started", "turn_id": "u3", "call_id": "c2"},
                {"event": "command.finished", "turn_id": "u2", "call_id": "c1", "status": "error"},
                {"event": "assistant.delta", "turn_id": "u3", "text": "abandoned"},
                {"event": "assistant.reset", "turn_id": "u3"},
            ]
            journal.write_text("".join(json.dumps(event) + "\n" for event in events), encoding="utf-8")
            data = live.feed(temp)
            failure, early_call, reply, priced_call, shared_call = data["items"]
            self.assertEqual(failure["model"]["usd"], .01)
            self.assertIsNone(early_call["model"])
            self.assertEqual(reply["model"]["usd"], .03)
            self.assertEqual(priced_call["model"]["usd"], .04)
            self.assertEqual(shared_call["model"], {"shared": True})
            self.assertEqual((early_call["status"], priced_call["status"]), ("error", "running"))
            self.assertEqual(data["typing"], "")

    def test_usage_totals_only_count_committed_model_usage_events(self):
        with tempfile.TemporaryDirectory() as temp:
            journal = Path(temp) / ".infinity" / "journal.jsonl"
            journal.parent.mkdir()
            usage = {"cost": .01, "total_tokens": 30}
            events = [{"event": "model.usage", "usage": usage},
                      {"event": "assistant.completed", "text": "model.usage", "usage": usage}]
            journal.write_text("\n".join(json.dumps(event) for event in [*events, events[0]]), encoding="utf-8")
            totals = live.usage_totals(temp)
            self.assertEqual((totals["calls"], totals["total"], totals["list_usd"]), (1, 30, .01))
            with journal.open("a", encoding="utf-8") as handle:
                handle.write("\n")
            totals = live.usage_totals(temp)
            self.assertEqual((totals["calls"], totals["total"], totals["list_usd"]), (2, 60, .02))

    def test_feed_merges_calls_keeps_replies_and_shows_text_being_written(self):
        with tempfile.TemporaryDirectory() as temp:
            journal = Path(temp) / ".infinity" / "journal.jsonl"
            journal.parent.mkdir()
            events = [{"event": "prompt.accepted", "text": "goal", "timestamp": 1},
                      {"event": "command.started", "call_id": "c1", "command": "file", "op": "read", "summary": "src/body.lisp"},
                      {"event": "command.finished", "call_id": "c1", "status": "error", "result": {"error": "nope"}},
                      {"event": "assistant.completed", "text": "done"},
                      {"event": "assistant.delta", "text": "wri"}, {"event": "assistant.delta", "text": "ting"}]
            journal.write_text("".join(json.dumps(e) + "\n" for e in events) + "{broken\n")
            data = live.feed(temp)
            self.assertEqual([item["kind"] for item in data["items"]], ["goal", "call", "say"])
            self.assertEqual((data["items"][1]["status"], data["items"][1]["error"]), ("error", '{"error": "nope"}'))
            self.assertEqual(data["typing"], "writing")

    def test_source_changes_mark_core_files_apart_from_extensions_and_notes(self):
        with tempfile.TemporaryDirectory() as temp:
            old, new = Path(temp, "old"), Path(temp, "new")
            for root in (old, new):
                (root / "extensions").mkdir(parents=True)
                (root / "body.lisp").write_text("(a)\n(b)\n")
            (new / "body.lisp").write_text("(a)\n(c)\n")
            (new / "extensions" / "x.lisp").write_text("(x)\n")
            changes = {c["path"]: c for c in live.source_changes(old, new, with_diff=True)}
            self.assertEqual((changes["body.lisp"]["core"], changes["body.lisp"]["added"], changes["body.lisp"]["removed"]),
                             (True, 1, 1))
            self.assertEqual((changes["extensions/x.lisp"]["core"], changes["extensions/x.lisp"]["status"]), (False, "added"))
            self.assertIn("+(c)", changes["body.lisp"]["diff"])


if __name__ == "__main__":
    unittest.main()
