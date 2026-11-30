import unittest
from pathlib import Path
from tempfile import TemporaryDirectory
from urllib.error import URLError
from unittest.mock import patch

from watcher import Server, Watcher, detect, follow, parse_verdict


def prompt(turn="u1", text="build the thing"):
    return {"event": "prompt.accepted", "task_id": "foreground", "turn_id": turn, "text": text}


def call(watcher, n, args='{"path":"a"}', status="ok", result="{}", turn="u1", command="file", op="read"):
    watcher.handle({"event": "command.started", "turn_id": turn, "call_id": f"c{n}",
                    "command": command, "op": op, "arguments": args})
    watcher.handle({"event": "command.finished", "turn_id": turn, "call_id": f"c{n}",
                    "command": command, "status": status, "result": result})


class WatcherTests(unittest.TestCase):
    def setUp(self):
        self.posts = []
        self.reviews = []

    def post(self, kind, turn, text):
        self.posts.append((kind, turn, text))
        return True

    def test_detectors_find_loops_but_not_progressing_work(self):
        def calls(signatures, errors=None):
            return [{"signature": s, "line": s, "error": (errors or {}).get(i)} for i, s in enumerate(signatures)]
        self.assertIsNone(detect(calls(["a", "b", "c", "d", "e", "f", "g"])))
        self.assertIn("ran 4 times", detect(calls(["x", "a", "a", "a", "a"]))[1])
        self.assertIn("cycle of 2", detect(calls(["a", "b", "a", "b", "a", "b"]))[1])
        self.assertIn("same error came back 3 times",
                      detect(calls(["a", "b", "c", "d", "e"], {0: "boom", 2: "boom", 4: "boom"}))[1])
        # The key stays the same while a repetition grows, so one loop is reviewed once per window.
        self.assertEqual(detect(calls(["a"] * 4))[0], detect(calls(["a"] * 9))[0])

    def test_pause_needs_an_earlier_observation_and_never_targets_the_process(self):
        watcher = Watcher(self.post, lambda system, user: '{"verdict": "pause", "observation": "same read again"}')
        watcher.handle(prompt())
        for n in range(1, 15):  # detected at call 4, reviewed again at call 14
            call(watcher, n)
        self.assertEqual([kind for kind, _, _ in self.posts], ["observation", "pause"])
        self.assertTrue(all(turn == "u1" for _, turn, _ in self.posts))
        call(watcher, 99)
        self.assertEqual(len(self.posts), 2)  # a paused turn is left alone

    def test_without_a_reviewer_the_detector_fact_is_only_observed(self):
        watcher = Watcher(self.post)
        watcher.handle(prompt())
        for n in range(1, 30):
            call(watcher, n)
        self.assertTrue(self.posts)
        self.assertTrue(all(kind == "observation" for kind, _, _ in self.posts))
        self.assertIn("The same call ran 4 times in a row", self.posts[0][2])

    def test_routine_review_after_25_calls_and_continue_stays_silent(self):
        def review(system, user):
            self.reviews.append(user)
            return '{"verdict": "continue", "observation": ""}'
        watcher = Watcher(self.post, review)
        watcher.handle(prompt())
        for n in range(1, 26):
            call(watcher, n, args=f'{{"path":"f{n}"}}')
        self.assertEqual(len(self.reviews), 1)
        self.assertIn("routine check after 25 calls", self.reviews[0])
        self.assertIn("Goal: build the thing", self.reviews[0])
        self.assertEqual(self.posts, [])

    def test_history_is_learned_without_acting_and_turns_end(self):
        watcher = Watcher(self.post)
        watcher.acting = False
        watcher.handle(prompt())
        for n in range(1, 10):
            call(watcher, n)
        self.assertEqual(self.posts, [])
        watcher.handle({"event": "assistant.completed", "task_id": "foreground", "turn_id": "u1"})
        self.assertNotIn("u1", watcher.turns)

    def test_subagent_calls_count_for_their_turn(self):
        watcher = Watcher(self.post)
        watcher.handle(prompt("u5"))
        for n in range(1, 5):
            call(watcher, n, turn="u5s1")
        self.assertEqual(self.posts[0][:2], ("observation", "u5"))

    def test_unparseable_reviewer_answers_mean_continue(self):
        self.assertEqual(parse_verdict("no json here"), ("continue", ""))
        self.assertEqual(parse_verdict('{"verdict": "explode"}'), ("continue", ""))

    def test_fixed_destination_never_falls_back_to_workspace_config(self):
        with TemporaryDirectory() as temp:
            state = Path(temp)
            (state / "server.json").write_text('{"url":"http://example.invalid"}')
            server = Server(state, "http://127.0.0.1:8200")
            with patch("watcher.LOCAL_HTTP.open", side_effect=URLError("not ready")) as request:
                self.assertFalse(server.post("heartbeat", None, "watching"))
            self.assertEqual([c.args[0].full_url for c in request.call_args_list],
                             ["http://127.0.0.1:8200/api/watcher"] * 2)

    def test_follow_does_not_open_an_organism_supplied_journal_link(self):
        with TemporaryDirectory() as temp:
            root = Path(temp)
            state = root / ".infinity"
            state.mkdir()
            secret = root / "valid-json"
            secret.write_text('{"token":"not for the watcher"}\n')
            journal = state / "journal.jsonl"
            journal.symlink_to(secret)
            self.assertEqual(follow(journal, 0), ([], 0))
            journal.unlink()
            journal.write_text('{"event":"prompt.accepted"}\n')
            self.assertEqual(follow(journal, 0), ([{"event": "prompt.accepted"}], journal.stat().st_size))


if __name__ == "__main__":
    unittest.main()
