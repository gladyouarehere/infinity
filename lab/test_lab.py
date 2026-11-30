import json
from pathlib import Path
import tempfile
import time
import unittest
from types import SimpleNamespace
from unittest.mock import patch

from genome import copy_genome
from lab import Lab, QUOTA_FALLBACK_SECONDS, Organism, improves, quota_block, select_parents


SPEC = {"levels": ["5-reuse"], "trials": 3}


def score(solved, usd, seconds=10):
    return {"solved": solved, "usd": usd, "seconds": seconds,
            "tasks": {"reuse": {"trials": 3, "solved": solved}}}


class SelectionTests(unittest.TestCase):
    def test_only_distinct_confirmed_genomes_from_the_same_setup_breed(self):
        baseline = score(3, .04)

        def contender(gid, digest, usd, measurement=SPEC, promoted=True):
            return {"id": gid, "digest": digest, "measurement": measurement,
                    "promoted": promoted, "baseline": baseline, "score": score(3, usd)}

        seed = {"id": "seed", "digest": "aa"}
        stale = contender("stale", "bb", .01, {"trials": 1})
        archive = [seed, stale, contender("best", "cc", .02), contender("duplicate", "cc", .03),
                   contender("second", "dd", .034), contender("no-gain", "ee", .039, promoted=False)]
        self.assertEqual(select_parents(archive, 3, 3, SPEC), ["best", "second", "best"])
        self.assertEqual(select_parents([seed, stale], 3, 2, SPEC), ["seed", "seed"])

    def test_efficiency_does_not_excuse_a_correctness_regression(self):
        self.assertFalse(improves(score(2, .01), score(3, .04)))
        self.assertFalse(improves(score(3, .039), score(3, .04)))
        self.assertTrue(improves(score(3, .03), score(3, .04)))
        self.assertTrue(improves(score(3, .04, 8), score(3, .04)))
        self.assertTrue(improves(score(3, .04), score(2, .02)))

    def test_unchanged_body_is_archived_without_grading_or_credentials(self):
        with tempfile.TemporaryDirectory() as tmp:
            lab = Lab.__new__(Lab)
            lab.archive_dir = Path(tmp)
            lab.seed = {"id": "seed", "generation": 0, "digest": "aa"}
            body = {"id": "g1-a", "generation": 1, "digest": "aa"}
            for meta in (lab.seed, body):
                (lab.archive_dir / meta["id"]).mkdir()
                lab.save_meta(meta)
            lab.env = {}
            lab.measure_archive()
            archived = next(meta for meta in lab.archive() if meta["id"] == body["id"])
            self.assertEqual(archived["duplicate_of"], "seed")
            self.assertNotIn("score", archived)

    def test_genome_import_rejects_links_and_keeps_executable_changes_distinct(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            source = root / "src"
            source.mkdir()
            script = source / "helper"
            script.write_text("body")
            digest = copy_genome(source, root / "copy")
            self.assertEqual(digest, copy_genome(root / "copy"))
            script.chmod(0o755)
            self.assertNotEqual(digest, copy_genome(source))
            (source / "linked").symlink_to(root / "copy", target_is_directory=True)
            with self.assertRaisesRegex(ValueError, "not a regular genome entry"):
                copy_genome(source)


class OrganismTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.dir = Path(directory.name)
        self.organism = Organism("g1-a", "seed", 1, 8200, self.dir)
        self.journal = self.dir / "workspace" / ".infinity" / "journal.jsonl"
        self.journal.parent.mkdir(parents=True)
        self.posted = []
        self.goals = ["first goal", "second goal"]

    def write(self, **event):
        event.setdefault("timestamp", int(time.time()))
        with self.journal.open("a", encoding="utf-8") as stream:
            stream.write(json.dumps(event) + "\n")

    def step(self, blocked=False):
        self.organism.view.poll()
        self.organism.step(self.goals, time.time(), blocked, lambda o, text: self.posted.append(text) or True)

    def test_goals_are_handed_out_one_at_a_time_when_idle(self):
        self.step()
        self.assertEqual(self.posted, ["first goal"])
        self.step()
        self.assertEqual(self.posted, ["first goal"])  # posted, not yet accepted
        self.write(event="prompt.accepted", task_id="foreground", turn_id="u1", text="first goal")
        self.write(event="command.started", turn_id="u1s1", call_id="c1", command="file", op="read", arguments="{}")
        self.write(event="command.finished", turn_id="u1s1", call_id="c1", command="file", status="error", result="nope")
        self.step()
        self.assertEqual((self.organism.status, self.organism.view.turn["calls"], self.organism.view.turn["errors"]),
                         ("working", 1, 1))
        self.write(event="assistant.completed", task_id="foreground", turn_id="u1")
        self.step()
        self.assertEqual((self.organism.goal_index, self.posted), (1, ["first goal", "second goal"]))

    def test_a_refused_turn_keeps_its_goal_and_blocks_until_the_window_resets(self):
        self.step()
        self.write(event="prompt.accepted", task_id="foreground", turn_id="u1", text="first goal")
        resets = int(time.time()) + 3600
        self.write(event="model.usage", task_id="foreground", turn_id="u1",
                   usage={"prompt_tokens": 100, "completion_tokens": 5, "cost": 0.01,
                          "rate_limit": {"status": "rejected", "resetsAt": resets,
                                         "unifiedWindows": {"five_hour": {"utilization": 1.0, "status": "rejected"}}}})
        self.write(event="task.status", task_id="foreground", turn_id="u1", status="failed",
                   error="Claude: You've hit your limit")
        self.step(blocked=True)
        self.assertEqual((self.organism.goal_index, self.organism.status, self.posted), (0, "quota", ["first goal"]))
        self.assertEqual(quota_block(self.organism.view, time.time()), resets)
        self.assertEqual(self.organism.view.usage["prompt_tokens"], 100)

    def test_a_failure_message_alone_blocks_for_a_while(self):
        self.write(event="prompt.accepted", task_id="foreground", turn_id="u1", text="x")
        self.write(event="task.status", task_id="foreground", turn_id="u1", status="failed", error="usage limit reached")
        self.organism.view.poll()
        until = quota_block(self.organism.view, time.time())
        self.assertTrue(until and until > time.time() + QUOTA_FALLBACK_SECONDS - 60)
        self.write(event="prompt.accepted", task_id="foreground", turn_id="u2", text="y")
        self.write(event="task.status", task_id="foreground", turn_id="u2", status="failed", error="syntax error")
        self.organism.view.poll()
        self.assertIsNone(quota_block(self.organism.view, time.time()))

    def test_a_death_hands_the_goal_to_the_revival_and_ends_the_dead_turn(self):
        self.step()
        self.write(event="prompt.accepted", task_id="foreground", turn_id="u1", text="first goal")
        self.step()
        self.write(event="process.died", cause="signal 9 (SIGKILL)")
        self.step()
        self.assertEqual((self.organism.goal_index, self.organism.view.turn), (1, None))
        self.assertEqual(self.posted, ["first goal", "second goal"])

    def test_growth_observes_refusal_before_dispatch_and_excludes_quota_time_from_hangs(self):
        now = [1000]
        self.step()
        self.write(event="prompt.accepted", task_id="foreground", turn_id="u1", text="first goal")
        self.write(event="model.usage", usage={"rate_limit": {"status": "rejected", "resetsAt": 1600}})
        self.write(event="task.status", task_id="foreground", turn_id="u1", status="failed", error="try again later")
        other = Organism("g1-b", "seed", 1, 8201, self.dir / "other")
        other.view.handle({"event": "prompt.accepted", "task_id": "foreground", "turn_id": "u2"})
        lab = Lab.__new__(Lab)
        lab.args = SimpleNamespace(minutes=30, hang_minutes=1)
        lab.organisms = [self.organism, other]
        lab.goals, lab.blocked_until = self.goals, None
        lab.refresh_containers = lambda **_: None
        dispatched = []

        def post(_, goal):
            dispatched.append((now[0], goal))
            lab.args.minutes = 0
            return True

        lab.post, lab.publish = post, lambda: None
        with patch("lab.time.time", side_effect=lambda: now[0]), \
             patch("lab.time.monotonic", side_effect=lambda: now[0]), \
             patch("lab.time.sleep", side_effect=lambda _: now.__setitem__(0, 1600)), \
             patch("lab.docker") as docker:
            lab.grow()
        docker.assert_not_called()
        self.assertEqual(dispatched, [(1600, "first goal")])
        self.assertEqual(lab.grown_seconds, 0)
        self.assertEqual(other.status, "working")


if __name__ == "__main__":
    unittest.main()
