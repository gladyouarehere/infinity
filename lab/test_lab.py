import json
from pathlib import Path
import tempfile
import time
import unittest

from lab import QUOTA_FALLBACK_SECONDS, Organism, quota_block, score, select_parents


def meta(gid, rate=None, usd=0.01, seconds=10.0):
    return {"id": gid, "score": None if rate is None else {"solve_rate": rate, "usd": usd, "seconds": seconds}}


class SelectionTests(unittest.TestCase):
    def test_parents_come_from_the_top_of_the_whole_archive_round_robin(self):
        archive = [meta("seed", 0.5), meta("g1-a", 0.7), meta("g1-b", 0.6), meta("g1-c")]
        self.assertEqual(select_parents(archive, 3, 2), ["g1-a", "g1-b"])
        # A weaker ancestor still parents once the population exceeds the better genomes.
        self.assertEqual(select_parents(archive, 3, 4), ["g1-a", "g1-b", "seed", "g1-a"])
        # Equal solve rates fall back to cost; an unmeasured genome ranks last.
        tied = [meta("dear", 0.5, usd=0.05), meta("cheap", 0.5, usd=0.01), meta("new")]
        self.assertEqual(select_parents(tied, 3, 3), ["cheap", "dear", "new"])
        self.assertEqual(select_parents([], 3, 2), [])

    def test_score_ranks_by_solved_trials_and_skips_unsolved_medians(self):
        result = score({"a": {"trials": 3, "solved": 3, "median_usd": 0.001, "median_seconds": 4.0},
                        "b": {"trials": 3, "solved": 0, "median_usd": None, "median_seconds": None}})
        self.assertEqual((result["solved"], result["trials"]), (3, 6))
        self.assertAlmostEqual(result["solve_rate"], 0.5)
        self.assertEqual((result["usd"], result["seconds"]), (0.001, 4.0))


class OrganismTests(unittest.TestCase):
    def setUp(self):
        self.dir = Path(tempfile.mkdtemp())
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


if __name__ == "__main__":
    unittest.main()
