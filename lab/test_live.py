import json
from pathlib import Path
import tempfile
import unittest

import live


class LiveViewTests(unittest.TestCase):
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
