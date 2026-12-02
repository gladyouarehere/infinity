import io
import json
from contextlib import ExitStack, nullcontext
from pathlib import Path
import tempfile
import time
import unittest
from types import SimpleNamespace
from unittest.mock import patch

from genome import copy_genome, export_genome, import_genome
from claude_relay import ClaudeQuotaError, ClaudeRelayError
from codex_relay import CodexQuotaError
from lab import hidden_verdict, CodexRelayError, Lab, QUOTA_FALLBACK_SECONDS, Organism, improves, main, prepare_state, quota_block, rank_key
from lab import snapshot_base
from tracks import HOLDOUT_TASKS, TRACKS, holdout_spec, track_spec


SPEC = {"levels": ["5-reuse"], "trials": 3}


def score(solved, usd, seconds=10):
    return {"solved": solved, "trials": 3, "usd": usd, "seconds": seconds,
            "repeatable": {"usd": True, "seconds": True},
            "tasks": {"reuse": {"trials": 3, "solved": solved}}}


class SelectionTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.lab = Lab.__new__(Lab)
        self.lab.archive_dir = Path(directory.name) / "archive"
        self.lab.state_dir = self.lab.archive_dir.parent
        self.lab.backend = "openrouter"
        self.lab.backups = Path(directory.name) / "backups"
        self.lab.args = SimpleNamespace(from_seed=False, from_genome=None, trials=3, grade_memory="256m",
                                        grade_cpus=1, parallel=1)
        self.lab.track, self.lab.bred = None, 0
        self.lab.measurement = SPEC
        self.lab.levels = ["5-reuse"]
        self.lab.env = {"OPENROUTER_API_KEY": "unused"}
        self.lab.publish = lambda: None
        self.seed = self.archive("seed", 0, "seed")
        self.lab.load_champion(self.seed)

    def archive(self, gid, generation, source):
        src = self.lab.archive_dir / gid / "src"
        src.mkdir(parents=True)
        (src / "load.lisp").write_text(source, encoding="utf-8")
        meta = {"id": gid, "generation": generation, "digest": copy_genome(src)}
        self.lab.save_meta(meta)
        return meta

    def test_winner_is_resumed_and_challenged_instead_of_the_seed(self):
        lab = self.lab
        self.archive("g1-a", 1, "qualifies")
        winner = self.archive("g1-b", 1, "wins")
        self.archive("g1-c", 1, "wins")
        lab.generation = 1
        with patch("lab.compare_genomes", side_effect=[(score(3, .04), score(3, .03)),
                                                      (score(3, .04), score(3, .02))]) as compare:
            lab.measure_generation()
        self.assertEqual([call.args[1].name for call in compare.call_args_list], ["g1-a", "g1-b"])
        self.assertEqual(compare.call_args_list[0].kwargs["variants"], compare.call_args_list[1].kwargs["variants"])
        lab.champion = None
        lab.load_champion(self.seed)
        self.assertEqual(lab.champion["digest"], winner["digest"])

        self.archive("g2-a", 2, "better than seed but not winner")
        self.archive("g2-b", 2, "cheap but wrong")
        lab.generation = 2
        with patch("lab.compare_genomes", side_effect=[(score(3, .02), score(3, .03)),
                                                      (score(3, .02), score(2, .01))]) as compare:
            lab.measure_generation()
        self.assertEqual([call.args[0].name for call in compare.call_args_list], ["g1-b", "g1-b"])
        self.assertEqual(lab.champion["id"], "g1-b")
        lab.measurement = {**SPEC, "trials": 4}
        with self.assertRaisesRegex(ValueError, "different grading settings"):
            lab.load_champion(self.seed)

    def test_qualifying_challengers_are_ranked_on_their_own_shared_fixture_results(self):
        self.archive("g1-a", 1, "cheaper")
        self.archive("g1-b", 1, "dearer, but its incumbent run was dearer still")
        self.lab.generation = 1
        with patch("lab.compare_genomes", side_effect=[(score(2, .01), score(3, .02)),
                                                      (score(2, .04), score(3, .03))]):
            self.lab.measure_generation()
        self.assertEqual(self.lab.champion["id"], "g1-a")

    def test_restart_grades_the_archived_cohort_before_growing_again(self):
        lab = self.lab
        winner = self.archive("g1-a", 1, "would qualify")
        self.archive("g1-b", 1, "provider error")
        lab.generation = 1
        lab.measurement = {**SPEC, "seed": self.seed["digest"], "image": "test-image",
                           "sandbox_limits": {"memory": "256m", "cpus": 1}}
        lab.save_champion(self.seed)
        with patch("lab.compare_genomes", side_effect=[(score(3, .04), score(3, .02)),
                                                      RuntimeError("provider failed")]) as first:
            with self.assertRaisesRegex(RuntimeError, "provider failed"):
                lab.measure_generation()
        self.assertEqual(lab.champion["id"], "seed")
        pending = json.loads(lab.pending_grade.read_text())
        failed = json.loads((lab.archive_dir / "g1-b/meta.json").read_text())
        self.assertIsNone(failed["qualified"])
        lab.champion = None
        lab.measurement = SPEC.copy()
        lab.args.generations = 1
        with patch("lab.snapshot_base"), \
             patch("lab.docker", return_value=SimpleNamespace(stdout="test-image")), \
             patch("lab.claude_binary", side_effect=AssertionError("resume must not start growth")), \
             patch("lab.compare_genomes", side_effect=[(score(3, .04), score(3, .02)),
                                                      (score(3, .04), score(3, .039))]) as resumed:
            lab.run()
        self.assertEqual(lab.champion["id"], winner["id"])
        self.assertEqual(lab.generation, 1)
        self.assertEqual(lab.phase, "finished")
        self.assertFalse(lab.pending_grade.exists())
        self.assertEqual([call.args for call in first.call_args_list], [call.args for call in resumed.call_args_list])
        self.assertEqual([call.kwargs["variants"] for call in first.call_args_list],
                         [call.kwargs["variants"] for call in resumed.call_args_list])
        self.assertEqual(resumed.call_args.kwargs["variants"], pending["variants"])
        final = json.loads((lab.archive_dir / "g1-b/meta.json").read_text())
        self.assertFalse(final["qualified"])
        self.assertNotIn("measure_error", final)

    def test_restart_after_promotion_does_not_grade_again_or_roll_back_the_winner(self):
        lab = self.lab
        winner = self.archive("g1-a", 1, "winner")
        lab.generation = 1
        save_champion = lab.save_champion

        def publish_then_stop(meta):
            save_champion(meta)
            raise KeyboardInterrupt

        with patch.object(lab, "save_champion", side_effect=publish_then_stop), \
             patch("lab.compare_genomes", return_value=(score(3, .04), score(3, .02))):
            with self.assertRaises(KeyboardInterrupt):
                lab.measure_generation()
        lab.load_champion(self.seed)
        with patch("lab.compare_genomes", side_effect=AssertionError("grading already finished")):
            lab.measure_generation(pending=json.loads(lab.pending_grade.read_text()))
        self.assertEqual(lab.champion["id"], winner["id"])
        self.assertFalse(lab.pending_grade.exists())

    def test_interrupted_track_grading_commits_progress_once(self):
        root = self.lab.archive_dir.parent
        for saved, wins, contest in ((False, True, False), (False, False, False),
                                     (True, False, False), (True, False, True)):
            with self.subTest(saved=saved, wins=wins, contest=contest):
                lab = self.lab
                lab.archive_dir = root / f"{saved}-{wins}-{contest}" / "archive"
                seed = self.archive("seed", 0, "seed")
                self.archive("g1-a", 1, "child")
                lab.track = TRACKS["data"]
                lab.args = SimpleNamespace(track="data", trials=5, generations=1, patience=5, exam=False,
                                           from_seed=False, from_genome=None)
                lab.measurement = track_spec("data", 5, backend="codex")
                lab.save_champion(seed)
                lab.generation, lab.bred = 0, 0
                lab.load_track_state()
                plan = [["log-counts", 5]]
                if contest:
                    lab.track_state.update(level=1, mastered=["log-counts"],
                                           contest={"level": "log-counts", "plan": plan})
                else:
                    lab.track_state["report"] = {"level": "log-counts"}
                lab.save_track_state()
                stats = {"solved": 5 if wins else 4, "trials": 5, "total_tokens": 30, "seconds": 1,
                         "failures": [] if wins else ["failed fixture"]}
                candidate = {**stats, "tasks": {"log-counts": stats}}
                lab.track_goal = lab.contest_goal = lambda *args: "growth goal"
                lab.grow_generation = lambda parent: None
                save_track_state = lab.save_track_state

                def stop_at_save():
                    if saved:
                        save_track_state()
                    raise KeyboardInterrupt

                with patch.object(lab, "measure", return_value=(None, candidate)) as measure, \
                     patch.object(lab, "save_track_state", side_effect=stop_at_save):
                    with self.assertRaises(KeyboardInterrupt):
                        lab.run_track(None)
                measure.assert_called_once()
                pending = json.loads(lab.pending_grade.read_text())
                lab.load_champion(seed)
                with patch.object(lab, "measure", return_value=(None, candidate)) as resumed, \
                     patch.object(lab, "grow_generation", side_effect=AssertionError("generation already grew")):
                    lab.run_track(pending)
                if saved or wins:
                    resumed.assert_not_called()
                else:
                    self.assertEqual(resumed.call_args_list, measure.call_args_list)
                history = [event["event"] for event in lab.track_state["history"]]
                expected = (["promoted", "mastered"] if wins else ["champion kept"] if contest else ["no winner"])
                self.assertEqual(history, [*expected, "stopped"])
                self.assertEqual(lab.track_state["mastered"], ["log-counts"] if wins or contest else [])
                self.assertEqual(lab.track_state["stall"], int(not wins and not contest))
                self.assertNotIn("contest", lab.track_state)
                self.assertFalse(lab.pending_grade.exists())

    def test_hidden_grading_outage_records_the_pause_and_resumes_the_same_comparison(self):
        lab = self.lab
        lab.track = TRACKS["data"]
        lab.measurement = {**track_spec("data", 5, backend="codex"), "holdout": holdout_spec(3, backend="codex")}
        lab.generation = 1
        self.archive("g1-a", 1, "child")
        plan = [["log-counts", 5]]
        passed = {"tasks": {"log-counts": {"solved": 5}}}
        with patch.object(lab, "measure", return_value=(None, passed)) as measure, \
             patch.object(lab, "hidden_comparison", side_effect=[RuntimeError("relay offline"), {"qualified": False}]) as hidden:
            with self.assertRaisesRegex(RuntimeError, "relay offline"):
                lab.measure_generation(plan)
            self.assertEqual(lab.phase, "grading paused: g1-a")
            failed = lab.archived_genome("g1-a")
            self.assertIsNone(failed["qualified"])
            self.assertEqual(failed["measure_error"], "relay offline")
            pending = json.loads(lab.pending_grade.read_text())
            result = lab.measure_generation(pending=pending)
        self.assertEqual(measure.call_args_list[0], measure.call_args_list[1])
        self.assertEqual(hidden.call_args_list[0], hidden.call_args_list[1])
        self.assertIsNone(result["winner"])
        self.assertNotIn("measure_error", lab.archived_genome("g1-a"))

    def test_adding_csv_keeps_the_incumbent_without_resetting_the_lineage(self):
        winner = self.archive("g1-a", 1, "log champion")
        self.lab.save_champion(winner)
        self.lab.champion = None
        self.lab.measurement = {**SPEC, "csv_holdout": True}
        self.lab.load_champion(self.seed)
        saved = json.loads((self.lab.archive_dir.parent / "champion.json").read_text())
        self.assertEqual(saved["id"], "g1-a")
        self.assertTrue(saved["measurement"]["csv_holdout"])
        self.lab.measurement = {**SPEC, "csv_holdout": True, "csv_format": "quoted-shuffled-v1"}
        self.lab.load_champion(self.seed)
        saved = json.loads((self.lab.archive_dir.parent / "champion.json").read_text())
        self.assertEqual(saved["id"], "g1-a")
        self.assertEqual(saved["measurement"]["csv_format"], "quoted-shuffled-v1")

    def test_efficiency_does_not_excuse_a_correctness_regression(self):
        self.assertFalse(improves(score(2, .01), score(3, .04)))
        self.assertFalse(improves(score(2, .01), score(2, .04)))
        self.assertFalse(improves(score(3, .039), score(3, .04)))
        self.assertTrue(improves(score(3, .03), score(3, .04)))
        self.assertTrue(improves(score(3, .04, 8), score(3, .04)))
        one_lucky_pair = {**score(3, .01), "repeatable": {"usd": False, "seconds": False}}
        self.assertFalse(improves(one_lucky_pair, score(3, .04)))
        self.assertTrue(improves(score(3, .04), score(2, .02)))
        previous = {**score(2, .04), "solved": 5, "trials": 6}
        previous["tasks"]["older"] = {"trials": 3, "solved": 3}
        cheaper = {**score(3, .01), "solved": 5, "trials": 6}
        cheaper["tasks"]["older"] = {"trials": 3, "solved": 2}
        self.assertFalse(improves(cheaper, previous))

    def test_codex_selection_compares_repeatable_tokens_not_subscription_dollars(self):
        def tokens(count, seconds=10, repeatable=True):
            report = score(3, None, seconds)
            del report["usd"]
            report.update(total_tokens=count, repeatable={"total_tokens": repeatable, "seconds": True})
            return report

        self.assertTrue(improves(tokens(900), tokens(1000)))
        self.assertFalse(improves(tokens(900, repeatable=False), tokens(1000)))
        self.assertFalse(improves(tokens(1001, 8), tokens(1000)))
        self.assertTrue(improves(tokens(1000, 8), tokens(1000)))
        self.assertFalse(improves(tokens(None, 8), tokens(1000)))
        self.assertLess(rank_key({"score": tokens(900)}), rank_key({"score": tokens(1000, 8)}))

    def test_unchanged_body_is_archived_without_grading_or_credentials(self):
        body = self.archive("g1-a", 1, "seed")
        self.lab.generation = 1
        self.lab.env = {}
        self.lab.measure_generation()
        archived = next(meta for meta in self.lab.archive() if meta["id"] == body["id"])
        self.assertEqual(archived["duplicate_of"], "seed")
        self.assertNotIn("score", archived)

    def test_short_growth_continues_one_draft_and_skips_an_unchanged_repair(self):
        lab = self.lab
        draft = self.archive("g1-a", 1, "partial")
        lab.track = TRACKS["data"]
        lab.level = lab.track[0]
        lab.generation = 2
        lab.backend = "opencode"
        lab.args.population = 2
        lab.track_state = {"last_generation": {"champion": "seed", "level": lab.level.name, "draft": draft["id"]}}
        with patch.object(lab, "spawn") as spawn, patch.object(lab, "grow"):
            lab.grow_generation("seed")
        self.assertEqual([call.args[:2] for call in spawn.call_args_list], [(0, "seed"), (1, "g1-a")])
        unchanged = self.archive("g2-b", 2, "partial")
        lab.save_meta({**unchanged, "parent": "g1-a"})
        with patch.object(lab, "measure", side_effect=AssertionError("unchanged draft graded again")):
            result = lab.measure_generation([[lab.level.name, 5]])
        self.assertIsNone(result["winner"])
        self.assertEqual(lab.archived_genome("g2-b")["duplicate_of"], "g1-a")
        lab.level = lab.track[1]
        self.assertIsNone(lab.repair_parent())

    def test_restore_from_git_backup_requires_current_correctness_but_not_a_speed_win(self):
        lab = self.lab
        older = self.archive("g1-a", 1, "older body")
        export_genome(lab.archive_dir, lab.backups, "g1-a")
        export_genome(lab.archive_dir, lab.backups, "seed")
        lab.archive_dir = lab.archive_dir.with_name("fresh-clone")
        lab.archive_dir.mkdir()
        import_genome(lab.backups, lab.archive_dir, "seed")
        lab.save_champion(self.seed)
        lab.args.from_genome = "g1-a"
        with patch("lab.compare_genomes", side_effect=[(score(3, .01), score(2, .01)),
                                                      (score(3, .01), score(3, .02))]) as compare:
            with self.assertRaisesRegex(ValueError, "did not pass"):
                lab.load_champion(self.seed)
            saved = json.loads((lab.archive_dir.parent / "champion.json").read_text())
            self.assertEqual(saved["id"], "seed")
            lab.load_champion(self.seed)
            lab.load_champion(self.seed)
        self.assertEqual(compare.call_count, 2)
        self.assertEqual(lab.champion["digest"], older["digest"])
        self.assertEqual((lab.archive_dir / "g1-a/src/load.lisp").read_text(), "older body")
        self.assertEqual((lab.archive_dir / "seed/src/load.lisp").read_text(), "seed")

    def test_restore_can_reuse_current_correctness_evidence_from_a_nonwinner(self):
        meta = self.archive("g1-a", 1, "correct but slower")
        self.lab.save_meta({**meta, "measurement": SPEC, "score": score(3, .02), "qualified": False})
        self.lab.env = {}
        self.lab.args.from_genome = "g1-a"
        self.lab.load_champion(self.seed)
        self.assertEqual(self.lab.champion["id"], "g1-a")

    def test_backup_deduplicates_preserves_empty_dirs_and_rejects_damaged_source(self):
        lab = self.lab
        for name in ("g1-a", "g1-b"):
            meta = self.archive(name, 1, "same body")
            source = lab.archive_dir / name / "src"
            (source / "empty").mkdir()
            (source / "load.lisp").chmod(0o755)
            meta.update(digest=copy_genome(source), private="must not be exported")
            lab.save_meta(meta)
            record = export_genome(lab.archive_dir, lab.backups, name)
            self.assertNotIn("private", record)
        self.assertEqual([path.name for path in lab.backups.iterdir() if path.is_dir()], [meta["digest"]])
        backup_src = lab.backups / meta["digest"] / "src"
        self.assertTrue((backup_src / "empty/.gitkeep").is_file())
        restored = lab.archive_dir.with_name("restored")
        restored.mkdir()
        import_genome(lab.backups, restored, "g1-a")
        self.assertTrue((restored / "g1-a/src/empty").is_dir())
        self.assertEqual(copy_genome(restored / "g1-a/src"), meta["digest"])
        (backup_src / "load.lisp").write_text("changed")
        with self.assertRaisesRegex(ValueError, "digest"):
            import_genome(lab.backups, restored, "g1-b")
        self.assertFalse((restored / "g1-b").exists())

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

    def test_retirement_keeps_a_hang_distinct_from_the_growth_deadline(self):
        lab = Lab.__new__(Lab)
        for before, after in (("hung", "hung"), ("working", "stopped"), ("done", "done"), ("dead", "dead")):
            with self.subTest(before=before):
                self.organism.status = before
                lab.retire(self.organism)
                self.assertEqual(self.organism.status, after)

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
        lab.backend = "openrouter"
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


class BackendTests(unittest.TestCase):
    def test_cli_defaults_to_the_claude_subscription_and_can_explicitly_run_the_others(self):
        with tempfile.TemporaryDirectory() as temp, patch("lab.Lab") as lab, patch("lab.serve"), \
             patch("lab.stop_containers"), patch("lab.signal.signal"), patch("sys.stdout"):
            for options, backend in (([], "claude"), (["--backend", "codex"], "codex"),
                                     (["--backend", "openrouter"], "openrouter")):
                with patch("sys.argv", ["lab.py", "--state-dir", temp, "run", *options]):
                    main()
                self.assertEqual(lab.call_args.args[0].backend, backend)

    def test_a_short_exhausted_window_is_waited_out_and_the_run_resumes(self):
        with tempfile.TemporaryDirectory() as temp, patch("lab.Lab") as lab, patch("lab.serve"), \
             patch("lab.stop_containers"), patch("lab.signal.signal"), patch("sys.stdout"), \
             patch("sys.argv", ["lab.py", "--state-dir", temp, "run", "--track", "data"]):
            lab.return_value.run.side_effect = [CodexQuotaError("You've hit your usage limit."), None]
            main()
        self.assertEqual(lab.return_value.run.call_count, 2)
        lab.return_value.wait_for_subscription.assert_called_once()
        self.assertEqual(lab.call_args.args[0].trials, 5)

    def test_an_exhausted_weekly_window_is_reported_without_the_usage_block(self):
        with tempfile.TemporaryDirectory() as temp, patch("lab.Lab") as lab, patch("lab.serve"), \
             patch("lab.stop_containers"), patch("lab.signal.signal"), patch("sys.stdout"), \
             patch("sys.stderr", new_callable=io.StringIO) as stderr, \
             patch("sys.argv", ["lab.py", "--state-dir", temp, "run"]):
            lab.return_value.run.side_effect = CodexQuotaError("You've hit your usage limit.")
            lab.return_value.wait_for_subscription.side_effect = CodexRelayError("weekly window resets Monday")
            with self.assertRaises(SystemExit) as stop:
                main()
        self.assertEqual(stop.exception.code, 1)
        self.assertIn("weekly window resets Monday", stderr.getvalue())
        self.assertNotIn("usage:", stderr.getvalue())

    def test_waiting_sleeps_to_the_short_reset_and_continues_the_lineage(self):
        lab = Lab.__new__(Lab)
        lab.model, lab.effort, lab.organisms = "gpt-6.1-terra", "low", []
        lab.args = SimpleNamespace(from_seed=True, from_genome="g9-a")
        lab.stop_all, lab.publish = lambda: None, lambda: None
        with patch("lab.time.time", return_value=1000), patch("lab.time.sleep") as sleep, \
             patch("lab.quota_reset", return_value=(4600, 300)):
            lab.wait_for_subscription(CodexQuotaError("usage limit"))
        sleep.assert_called_once_with(3660)
        self.assertEqual((lab.args.from_seed, lab.args.from_genome, lab.blocked_until), (False, None, None))
        with patch("lab.quota_reset", return_value=(9000, 10080)), \
             self.assertRaisesRegex(CodexRelayError, "7-day window resets"):
            lab.wait_for_subscription(CodexQuotaError("usage limit"))

    def test_a_claude_five_hour_limit_is_waited_out_and_the_weekly_reserve_stops_the_run(self):
        lab = Lab.__new__(Lab)
        lab.model, lab.effort, lab.organisms = "claude-haiku-5-5", "low", []
        lab.args = SimpleNamespace(from_seed=True, from_genome=None)
        lab.stop_all, lab.publish = lambda: None, lambda: None
        with patch("lab.time.time", return_value=1000), patch("lab.time.sleep") as sleep, \
             patch("lab.quota_reset", side_effect=AssertionError("Codex limits are not consulted")):
            lab.wait_for_subscription(ClaudeQuotaError("five-hour window refuses", 4600, "five_hour"))
            sleep.assert_called_once_with(3660)
            self.assertFalse(lab.args.from_seed)
            with self.assertRaisesRegex(ClaudeRelayError, "seven-day.*run the same command then"):
                lab.wait_for_subscription(ClaudeQuotaError("seven-day window at 90%", 900000, "seven_day"))

    def test_state_directory_refuses_to_adopt_unrelated_files(self):
        with tempfile.TemporaryDirectory() as temp:
            directory = Path(temp)
            unrelated = directory / "base"
            unrelated.mkdir()
            sample = unrelated / "keep"
            sample.write_text("not lab data")
            with self.assertRaisesRegex(ValueError, "not lab state"):
                prepare_state(directory)
            self.assertEqual(sample.read_text(), "not lab data")

            pilot = directory / "pilot"
            prepare_state(pilot)
            (pilot / "base").mkdir()
            prepare_state(pilot)

    def test_growth_stops_before_posting_on_a_trusted_provider_failure(self):
        lab = Lab.__new__(Lab)
        lab.backend = "codex"
        lab.organisms = [SimpleNamespace(relay=SimpleNamespace(quota=None, metrics=lambda: (None, True)), id="g1-a")]
        with self.assertRaisesRegex(CodexRelayError, "failed during growth of g1-a"):
            lab.grow()

    def test_growth_stops_when_the_subscription_window_is_exhausted(self):
        lab = Lab.__new__(Lab)
        relay = SimpleNamespace(quota="You've hit your usage limit.", metrics=lambda: (None, False))
        lab.organisms = [SimpleNamespace(relay=relay, id="g1-a")]
        with self.assertRaisesRegex(CodexQuotaError, "usage limit"):
            lab.grow()

    def test_codex_track_uses_isolated_state_and_no_openrouter_key(self):
        with tempfile.TemporaryDirectory() as temp, patch.dict("os.environ", {"OPENROUTER_API_KEY": "keep-on-host"}), \
             patch("lab.dotenv", side_effect=AssertionError("Codex must not read OpenRouter settings")):
            directory = Path(temp)
            args = SimpleNamespace(track="data", levels="", trials=3, backend="codex", model=None,
                                   effort="low", state_dir=directory, grade_memory="1g", grade_cpus=1, parallel=1)
            lab = Lab(args)
            self.assertEqual((lab.backend, lab.model, lab.effort), ("codex", "gpt-6-luna", "low"))
            self.assertEqual((lab.measurement["model"], lab.measurement["reasoning"]), ("gpt-6.2-sol", "high"))
            self.assertEqual(lab.archive_dir, directory / "archive")
            self.assertNotEqual(lab.label, "infinity-lab")
            self.assertNotIn("OPENROUTER_API_KEY", lab.env)
            with patch("lab.compare_genomes") as compare:
                lab.measure(None, "seed", [["log-counts", 3]])
            self.assertIsNone(compare.call_args.kwargs["key"])
            self.assertEqual(compare.call_args.kwargs["spec"]["provider"], "codex")

    def test_codex_growth_starts_a_networkless_body_with_only_the_relay(self):
        with tempfile.TemporaryDirectory() as temp, ExitStack() as stack:
            directory = Path(temp)
            args = SimpleNamespace(track="data", levels="", trials=3, backend="codex", model=None,
                                   effort="low", state_dir=directory, minutes=1, memory="1g", cpus=1)
            lab = Lab(args)
            lab.level = SimpleNamespace(make=lambda *_: None)
            (directory / "base").mkdir()
            (lab.archive_dir / "seed/src").mkdir(parents=True)
            (lab.archive_dir / "seed/src/load.lisp").write_text("; seed")
            relay = SimpleNamespace(metrics=lambda: (321, False))
            with patch("lab.codex_socket", return_value=nullcontext(relay)) as bridge, \
                 patch("lab.docker", return_value=SimpleNamespace(returncode=0)) as docker, \
                 patch("lab.open_organism_proxy", return_value=9123), patch("lab.subprocess.Popen"):
                lab.spawn(0, "seed", stack)
            self.assertEqual(bridge.call_args.args[1:3], ("gpt-6-luna", "low"))
            self.assertEqual([call.args[0] for call in docker.call_args_list], ["create", "start"])
            create = docker.call_args_list[0].args
            self.assertIn("--network", create)
            self.assertEqual(create[create.index("--network") + 1], "none")
            self.assertNotIn("-p", create)
            self.assertNotIn("INFINITY_PROVIDER=claude", create)
            self.assertIn("INFINITY_PROVIDER=codex", create)
            self.assertIn(f"{bridge.call_args.args[0] / 'relay.sock'}:/codex-relay.sock:ro", create)
            self.assertTrue(any(flag.endswith("/codex_relay.py:/usr/local/bin/codex:ro") for flag in create))
            self.assertEqual(lab.organisms[0].port, 9123)
            self.assertEqual(lab.organisms[0].usage(), {"total_tokens": 321})


    def test_claude_track_keeps_the_login_on_the_host_and_no_openrouter_key(self):
        with tempfile.TemporaryDirectory() as temp, patch.dict("os.environ", {"OPENROUTER_API_KEY": "keep-on-host"}), \
             patch("lab.dotenv", side_effect=AssertionError("Claude must not read OpenRouter settings")), \
             patch("lab.claude_binary", return_value="/opt/claude"):
            directory = Path(temp)
            args = SimpleNamespace(track="data", levels="", trials=5, backend="claude", model=None, effort=None,
                                   state_dir=directory, grade_memory="1g", grade_cpus=1, parallel=1, reserve=10)
            lab = Lab(args)
            # Organisms grow with the stronger model; every child is graded with the fixed preset.
            self.assertEqual((lab.backend, lab.model, lab.effort), ("claude", "claude-sonnet-5-5", "medium"))
            self.assertEqual((lab.measurement["model"], lab.measurement["reasoning"]), ("claude-haiku-5-5", "low"))
            self.assertEqual((lab.login.binary, lab.login.model), ("/opt/claude", "claude-haiku-5-5"))
            self.assertNotIn("OPENROUTER_API_KEY", lab.env)
            self.assertEqual(lab.measurement["efficiency_metric"], "usd")
            with patch("lab.compare_genomes") as compare:
                lab.measure(None, "seed", [["log-counts", 5]])
            self.assertIsNone(compare.call_args.kwargs["key"])
            self.assertIs(compare.call_args.kwargs["login"], lab.login)
            self.assertEqual(compare.call_args.kwargs["spec"]["provider"], "claude")
            self.assertEqual(compare.call_args.kwargs["spec"]["model"], "claude-haiku-5-5")
            chosen = Lab(SimpleNamespace(**{**vars(args), "model": "claude-opus-5-5", "effort": "high"}))
            self.assertEqual((chosen.model, chosen.effort, chosen.measurement), ("claude-opus-5-5", "high", lab.measurement))
            for model, effort in (("opus", None), ("claude-sonnet-5-5", "extreme")):
                with self.assertRaisesRegex(ValueError, "full Claude model ID"):
                    Lab(SimpleNamespace(**{**vars(args), "model": model, "effort": effort}))

    def test_claude_growth_starts_a_networkless_body_with_only_the_shim_and_socket(self):
        with tempfile.TemporaryDirectory() as temp, ExitStack() as stack, \
             patch("lab.claude_binary", return_value="/opt/claude"):
            directory = Path(temp)
            args = SimpleNamespace(track="data", levels="", trials=5, backend="claude", model=None, effort=None,
                                   state_dir=directory, minutes=1, memory="1g", cpus=1, turn_usd=10, reserve=10)
            lab = Lab(args)
            lab.level = SimpleNamespace(make=lambda *_: None)
            lab.track_state = {"report": None, "last_generation": None}
            (directory / "base").mkdir()
            (lab.archive_dir / "seed/src").mkdir(parents=True)
            (lab.archive_dir / "seed/src/load.lisp").write_text("; seed")
            relay = SimpleNamespace(spent=lambda: 0.0123)
            with patch("lab.claude_socket", return_value=nullcontext(relay)) as bridge, \
                 patch("lab.docker", return_value=SimpleNamespace(returncode=0)) as docker, \
                 patch("lab.open_organism_proxy", return_value=9124), patch("lab.subprocess.Popen"):
                lab.spawn(0, "seed", stack)
            self.assertEqual(bridge.call_args.args[1:4], ("claude-sonnet-5-5", "medium", 180))
            self.assertIs(bridge.call_args.kwargs["login"], lab.login)
            self.assertEqual([call.args[0] for call in docker.call_args_list], ["create", "start"])  # no login copied
            create = docker.call_args_list[0].args
            self.assertEqual(create[create.index("--network") + 1], "none")
            self.assertNotIn("-p", create)
            self.assertIn("INFINITY_PROVIDER=claude", create)
            self.assertIn("INFINITY_CLAUDE_MODEL=claude-sonnet-5-5", create)
            self.assertIn(f"{bridge.call_args.args[0] / 'relay.sock'}:/claude-relay.sock:ro", create)
            self.assertTrue(any(flag.endswith("/claude_relay.py:/usr/local/bin/claude:ro") for flag in create))
            self.assertFalse(any(".credentials" in str(flag) or "/opt/claude" in str(flag) for flag in create))
            self.assertEqual(lab.organisms[0].usage()["cost"], 0.0123)


class TrackTests(unittest.TestCase):
    def test_growth_workspace_excludes_reports_that_name_hidden_tasks(self):
        with tempfile.TemporaryDirectory() as temp:
            target = Path(temp)
            snapshot_base(target, track=True)
            for path in ("start.sh", "boot.lisp", "src/load.lisp", "tests/run.lisp", "web/index.html",
                         "desktop/client.lisp", "desktop.lisp", "infinity-live.asd"):
                self.assertTrue((target / path).is_file(), path)
            for path in ("README.md", "BOOTSTRAP.md", "EVOLUTION-LAB.md", "Research-Paper", "lab", "evaluation", ".env", ".tickets"):
                self.assertFalse((target / path).exists(), path)
            suite_target = Path(temp) / "suite"
            snapshot_base(suite_target, track=False)
            self.assertFalse((suite_target / ".tickets").exists())

    def test_draft_selection_skips_zero_solve_bodies_keeps_best_across_generations_and_uses_holdout(self):
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        lab = Lab.__new__(Lab)
        lab.archive_dir, lab.track = root / "archive", TRACKS["data"]
        lab.champion, lab.generation = {"id": "g1-a", "digest": "aa"}, 1
        lab.track_state = {"mastered": ["log-counts"], "stall": 0, "history": [], "level": 1}
        level, plan = TRACKS["data"][1], [["csv-totals", 5], ["log-counts", 2]]

        def body(oid, csv_solved, log_solved=1, holdout=None):
            entry = {"id": oid, "score": {"tasks": {
                "csv-totals": {"solved": csv_solved, "trials": 5, "failures": []},
                "log-counts": {"solved": log_solved, "trials": 1, "failures": []}}}}
            if holdout is not None:
                solved, usd = holdout
                score = {"solved": solved, "trials": 12, "usd": usd, "seconds": 40.0,
                         "paired": {"trials": 12, "usd": usd, "seconds": 40.0}}
                entry["holdout"] = {"score": score, "champion": score}
            return entry

        # A broken 0-solve body is never continued as a draft.
        lab.generation = 2
        lab.after_generation(level, {"winner": None, "tested": [body("g2-a", 0, 0)]}, plan)
        self.assertIsNone(lab.track_state["last_generation"]["draft"])

        # Among two check-passing bodies that lost holdout, the stronger hidden-task body becomes the draft.
        lab.generation = 3
        lab.after_generation(level, {"winner": None, "tested": [
            body("g3-a", 5, 1, holdout=(10, 0.008)), body("g3-b", 5, 1, holdout=(12, 0.009))]}, plan)
        self.assertEqual(lab.track_state["last_generation"]["draft"], "g3-b")

        # A weaker next generation or an empty generation preserves the stronger earlier draft.
        lab.generation = 4
        lab.after_generation(level, {"winner": None, "tested": [body("g4-a", 2, 1)]}, plan)
        self.assertEqual(lab.track_state["last_generation"]["draft"], "g3-b")
        lab.generation = 5
        lab.after_generation(level, {"winner": None, "tested": []}, plan)
        self.assertEqual(lab.track_state["last_generation"]["draft"], "g3-b")

    def test_track_grades_children_alone_feeds_back_their_failures_and_stops_on_a_plateau(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        lab = Lab.__new__(Lab)
        lab.archive_dir = Path(directory.name) / "archive"
        lab.args = SimpleNamespace(track="data", trials=5, patience=2, generations=0, exam=None,
                                   from_seed=True, from_genome=None, population=2, minutes=5)
        lab.track, lab.measurement = TRACKS["data"], track_spec("data", 5, backend="codex")
        lab.model, lab.effort = "gpt-6-luna", "max"
        lab.champion, lab.generation, lab.track_state, lab.level = {"id": "g1-a", "digest": "aa"}, 1, None, None
        lab.bred, lab.publish = 0, lambda: None

        def task(solved, failures=(), trials=5, skipped=0):
            stats = {"solved": solved, "trials": trials, "seconds": 5.0, "total_tokens": 1600,
                     "failures": list(failures)}
            return {**stats, "skipped": skipped} if skipped else stats

        checks = iter([
            {"tasks": {"log-counts": task(5)}},
            {"tasks": {"csv-totals": task(5), "log-counts": task(0, ["wrong counts"] * 2, trials=2)}},
        ])
        generations = iter([
            {"winner": None, "baseline": None, "tested": [
                {"id": "g2-a", "score": {"tasks": {"csv-totals": task(3, ["wrong or missing totals.json"], trials=4, skipped=1),
                                     "log-counts": task(0, trials=0, skipped=2)}}},
                {"id": "g2-b", "score": {"tasks": {"csv-totals": task(1, ["ran out of time"], trials=2, skipped=3),
                                     "log-counts": task(0, trials=0, skipped=2)}}}]},
            {"winner": None, "baseline": None, "tested": []},
        ])
        exams, checks_used, plans, goals = [], [], [], []

        def measure(incumbent, candidate, plan, variants=None, *, report=None, required=None):
            if report.startswith("check-"):
                checks_used.append((plan, required))
                return None, next(checks)
            exams.append((incumbent, candidate, plan, required))
            tasks = {"tasks": {name: task(5) for name, _ in plan}}
            return tasks, tasks

        def measure_generation(plan=None, pending=None):
            plans.append(plan)
            return {**next(generations), "run": len(plans)}

        lab.measure, lab.measure_generation = measure, measure_generation
        lab.grow_generation = lambda parent: goals.append((parent, lab.goals[0]))
        lab.run_track(None)

        self.assertEqual(checks_used, [([["log-counts", 5]], {"log-counts": 5}),
                                       ([["csv-totals", 5], ["log-counts", 2]], {"csv-totals": 5, "log-counts": 1})])
        self.assertEqual(plans, [[["csv-totals", 5], ["log-counts", 2]]] * 2)
        first, second = (goal for _, goal in goals)
        self.assertIn(f"level 2 of {len(TRACKS['data'])}", first)
        self.assertIn("all start from the champion", first)
        self.assertIn("growth window is 5 minutes", first)
        self.assertIn("one starts from the measured draft g2-a", second)
        self.assertIn("with gpt-6.2-sol at high effort, the same for every body", first)
        self.assertNotIn("hidden tasks", first)
        self.assertIn("up to 2 new inputs of each mastered level (log-counts)", first)
        self.assertIn("5 of 5 inputs solved, median 5 s and 1,600 tokens", first)
        self.assertIn("Regressions on mastered levels: log-counts: 0 of 2 solved", first)
        self.assertNotIn("Previous generation", first)
        self.assertIn("Previous generation: 2 changed bodies took the same check and none "
                      "qualified for promotion; the best solved 3 of the 5 inputs", second)
        self.assertIn("csv-totals: wrong or missing totals.json; csv-totals: ran out of time", second)
        self.assertEqual([parent for parent, _ in goals], ["g1-a", "g1-a"])
        self.assertEqual(exams, [(None, "g1-a", [[level.name, 5] for level in TRACKS["data"]], None)])
        report = json.loads((lab.archive_dir.parent / "track-report.json").read_text())
        self.assertEqual((report["stopped"], report["mastered"]), ("no progress for 2 generations", ["log-counts"]))
        self.assertEqual(report["reference"], "g1-a")
        self.assertEqual([event["event"] for event in report["history"]],
                         ["mastered", "not yet", "no winner", "no distinct body", "stopped"])
        self.assertEqual(report["exam"]["sessions"]["champion"]["total_tokens"], 1600)

    def test_restarting_a_finished_lineage_does_not_examine_the_same_champion_again(self):
        with tempfile.TemporaryDirectory() as temp:
            lab = Lab.__new__(Lab)
            lab.archive_dir, lab.track, lab.bred, lab.generation = Path(temp) / "archive", TRACKS["data"], 0, 11
            lab.publish = lambda: None
            lab.args = SimpleNamespace(track="data", patience=5, generations=20, exam=None, from_seed=False, from_genome=None)
            lab.champion = {"id": "g11-b", "digest": "d11"}
            Path(temp, "track.json").write_text(json.dumps({"track": "data", "start": "seed", "level": len(TRACKS["data"]), "mastered": [],
                "report": None, "stall": 0, "history": [{"event": "stopped", "reason": "track complete"}]}))
            Path(temp, "track-report.json").write_text(json.dumps({"champion_digest": "d11", "stopped": "track complete"}))
            with patch.object(Lab, "final_exam", side_effect=AssertionError("examined twice")):
                lab.run_track(None)
            self.assertEqual(len(lab.track_state["history"]), 1)
            lab.champion = {"id": "g12-a", "digest": "d12"}  # a different champion is examined
            with patch.object(Lab, "final_exam") as exam:
                lab.run_track(None)
            exam.assert_called_once_with("track complete")

    def test_generation_limit_defers_exam_unless_requested_and_resumes_a_pending_exam(self):
        with tempfile.TemporaryDirectory() as temp:
            lab = Lab.__new__(Lab)
            lab.archive_dir, lab.track = Path(temp) / "archive", TRACKS["data"]
            lab.bred, lab.generation, lab.champion = 1, 7, {"id": "g7-a", "digest": "abc"}
            lab.args = SimpleNamespace(track="data", patience=5, generations=1, exam=None,
                                       from_seed=False, from_genome=None)
            lab.track_state = {"track": "data", "level": 1, "stall": 0, "history": []}
            lab.save_track_state()
            with patch.object(lab, "final_exam") as exam:
                lab.run_track(None)
                exam.assert_not_called()
                reason = "generation limit of this run"
                self.assertEqual(lab.track_state["history"][-1]["reason"], reason)
                lab.args.exam = True
                lab.run_track(None)
                exam.assert_called_once_with(reason)
                exam.reset_mock()
                lab.track_state["pending_measurement"] = {"report": "exam-seed-g7-a-123"}
                lab.save_track_state()
                lab.args.exam, lab.bred = False, 0
                lab.run_track(None)
                exam.assert_called_once_with(reason)

    def test_a_track_promotion_needs_a_repeatable_win_over_the_champion_on_hidden_tasks(self):
        with tempfile.TemporaryDirectory() as temp:
            lab = Lab.__new__(Lab)
            lab.archive_dir = Path(temp) / "archive"
            lab.args = SimpleNamespace(track="data", trials=5, population=2, patience=5, minutes=5)
            lab.track, lab.level, lab.model, lab.effort = TRACKS["data"], TRACKS["data"][0], "gpt-6-luna", "max"
            lab.measurement = {**track_spec("data", 5, backend="codex"), "holdout": holdout_spec(3, backend="codex")}
            lab.champion, lab.generation, lab.publish = {"id": "g1-a", "digest": "aa"}, 2, lambda: None
            lab.track_state = {"mastered": [], "stall": 0, "history": [], "level": 0, "report": {
                "level": "log-counts", "champion": "g1-a", "solved": 0, "trials": 1, "planned": 5, "seconds": None,
                "total_tokens": None, "regressions": {}, "failures": ["log-counts: wrong counts"], "cases": []}}
            metas = {name: {"id": name, "generation": 2, "digest": digest} for name, digest in (("g2-a", "bb"), ("g2-b", "cc"))}
            for name in metas:
                (lab.archive_dir / name).mkdir(parents=True)
            passed = {"tasks": {"log-counts": {"solved": 5, "trials": 5, "total_tokens": 900, "seconds": 5.0, "failures": []}},
                      "solved": 5, "trials": 5, "total_tokens": 900, "seconds": 5.0}

            def hidden(tokens, repeatable):
                return {"tasks": {task: {"solved": 3, "trials": 3, "total_tokens": tokens, "seconds": 20.0, "failures": []}
                                  for task in HOLDOUT_TASKS},
                        "solved": 12, "trials": 12, "total_tokens": tokens * 4, "seconds": 80.0,
                        "paired": {"trials": 12, "total_tokens": tokens * 4, "seconds": 80.0},
                        "repeatable": {"total_tokens": repeatable, "seconds": False}}
            champion = hidden(1000, False)
            results = {"g2-a": (champion, hidden(990, False)), "g2-b": (champion, hidden(800, True))}
            plan = [["log-counts", 5]]
            with patch.object(Lab, "archive", return_value=list(metas.values())), \
                 patch.object(Lab, "archived_genome", side_effect=lambda name: dict(metas[name])), \
                 patch.object(Lab, "measure", return_value=(None, passed)), \
                 patch.object(Lab, "measure_holdout", side_effect=lambda old, new, report: results[new]) as compare:
                result = lab.measure_generation(plan)
                self.assertEqual(result["winner"]["id"], "g2-b")  # both passed the check; only g2-b beat the champion
                self.assertEqual([call.args[:2] for call in compare.call_args_list], [("g1-a", "g2-a"), ("g1-a", "g2-b")])
                self.assertFalse(result["tested"][0]["holdout"]["improves"])

                lab.champion, results["g2-b"] = {"id": "g1-a", "digest": "aa"}, (champion, hidden(990, False))
                result = lab.measure_generation(plan)
            self.assertIsNone(result["winner"])
            lab.after_generation(lab.level, result, plan)
            goal = lab.track_goal(lab.level, "Read logs/app.log ...")
            self.assertIn("2 of them passed the check but did not beat the champion on the hidden tasks: 12 of 12 solved, "
                          "3,960 tokens and 80 s against the champion's 12 of 12, 4,000 tokens and 80 s", goal)
            self.assertIn("compared with the current champion on hidden tasks of other kinds than this track, which no "
                          "organism sees: both get the same 12 inputs, each within 120 seconds", goal)
            self.assertIn("Leave behind a body that passes the next check and wins this comparison.", goal)
            for task in HOLDOUT_TASKS:
                self.assertNotIn(task, goal)

    def test_a_single_hidden_miss_is_rechecked_before_it_decides_anything(self):
        def side(solved, usd, seconds, repeatable=(False, False)):
            tasks = {task: {"solved": 3, "trials": 3, "usd": usd / 4, "seconds": seconds / 4} for task in HOLDOUT_TASKS}
            for task, count in solved.items():
                tasks[task]["solved"] = count
            return {"tasks": tasks, "solved": sum(t["solved"] for t in tasks.values()), "trials": 12, "usd": usd,
                    "seconds": seconds, "paired": {"usd": usd, "seconds": seconds},
                    "repeatable": {"usd": repeatable[0], "seconds": repeatable[1]}}

        def again(misses):
            return {"tasks": {"ledger-cents": {"solved": 3 - misses, "trials": 3}}}
        # Generation 16: g16-a "won" only by the champion's one miss, which the second round does not repeat.
        self.assertEqual(hidden_verdict(side({"ledger-cents": 2}, 0.0081, 83), side({}, 0.0072, 68), (again(0), again(0))),
                         {"qualified": False, "reason": "not repeatably cheaper or faster"})
        # g16-b's one miss no longer disqualifies it; a repeated 15% saving would now win.
        self.assertTrue(hidden_verdict(side({}, 0.0080, 70), side({"ledger-cents": 2}, 0.0068, 66, (True, False)),
                                       (again(0), again(0)))["qualified"])
        self.assertEqual(hidden_verdict(side({}, 0.008, 70), side({"ledger-cents": 2}, 0.005, 40, (True, True)),
                                        (again(0), again(1))), {"qualified": False, "reason": "fails ledger-cents"})
        self.assertEqual(hidden_verdict(side({"ledger-cents": 1}, 0.008, 70), side({}, 0.009, 80), (again(1), again(0))),
                         {"qualified": True, "reason": "passes ledger-cents, which the champion fails"})

    def test_the_hidden_comparison_repeats_only_tasks_with_a_miss(self):
        lab = Lab.__new__(Lab)
        lab.measurement = {"holdout": holdout_spec(3, backend="claude")}
        paired = {"usd": 1.0, "seconds": 10.0}
        first = ({"tasks": {"sum-amounts": {"solved": 3, "trials": 3}, "ledger-cents": {"solved": 2, "trials": 3}},
                  "paired": paired},
                 {"tasks": {"sum-amounts": {"solved": 3, "trials": 3}, "ledger-cents": {"solved": 3, "trials": 3}},
                  "paired": paired, "repeatable": {"usd": False, "seconds": False}})
        second = ({"tasks": {"ledger-cents": {"solved": 3, "trials": 3}}}, {"tasks": {"ledger-cents": {"solved": 3, "trials": 3}}})
        with patch.object(Lab, "measure_holdout", side_effect=[first, second]) as measure:
            result = lab.hidden_comparison("g1-a", "g2-a", "r")
        self.assertEqual(measure.call_args_list[1].args, ("g1-a", "g2-a", "r-retry", ["ledger-cents"]))
        self.assertEqual((result["qualified"], result["retry"]["champion"]), (False, second[0]))

    def test_hidden_comparison_skips_retries_that_cannot_change_the_verdict(self):
        lab = Lab.__new__(Lab)
        lab.measurement = {"holdout": holdout_spec(3, backend="claude", track="data-transfer")}
        paired = {"usd": 1.0, "seconds": 10.0}
        # Already rejected on paired latency: skip retry even though another task had a miss.
        slow_first = (
            {"tasks": {"sum-amounts": {"solved": 3, "trials": 3}, "ledger-cents": {"solved": 2, "trials": 3}},
             "paired": paired},
            {"tasks": {"sum-amounts": {"solved": 3, "trials": 3}, "ledger-cents": {"solved": 3, "trials": 3}},
             "paired": paired, "repeatable": {"usd": True, "seconds": False},
             "latency_pairs": {"sum-amounts": {"both_solved": 3, "slower": 2},
                               "ledger-cents": {"both_solved": 2, "slower": 0}}})
        with patch.object(Lab, "measure_holdout", return_value=slow_first) as measure:
            result = lab.hidden_comparison("g1-a", "g2-a", "r-slow")
        self.assertEqual(measure.call_count, 1)
        self.assertFalse(result["qualified"])
        self.assertIn("slower", result["reason"])

        # A task where both sides already missed > 1 inputs is already failed for both and is not retried.
        lab.measurement = {"holdout": holdout_spec(3, backend="claude")}
        both_failed = (
            {"tasks": {"sum-amounts": {"solved": 1, "trials": 3}, "ledger-cents": {"solved": 2, "trials": 3}},
             "paired": paired},
            {"tasks": {"sum-amounts": {"solved": 1, "trials": 3}, "ledger-cents": {"solved": 3, "trials": 3}},
             "paired": paired, "repeatable": {"usd": False, "seconds": False}})
        retry = ({"tasks": {"ledger-cents": {"solved": 3, "trials": 3}}},
                 {"tasks": {"ledger-cents": {"solved": 3, "trials": 3}}})
        with patch.object(Lab, "measure_holdout", side_effect=[both_failed, retry]) as measure:
            lab.hidden_comparison("g1-a", "g2-a", "r-both-failed")
        self.assertEqual(measure.call_args_list[1].args, ("g1-a", "g2-a", "r-both-failed-retry", ["ledger-cents"]))

    def test_transfer_requires_a_paired_holdout_and_describes_its_latency_threshold(self):
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        args = SimpleNamespace(track="data-transfer", levels="", trials=3, backend="codex", model=None,
                               effort=None, state_dir=root, minutes=5, population=1, holdout=False, holdout_trials=2)
        with self.assertRaisesRegex(ValueError, "requires --holdout"):
            Lab(args)
        args.holdout, args.holdout_trials = True, 1
        with self.assertRaisesRegex(ValueError, "at least two"):
            Lab(args)
        args.holdout_trials = 2
        lab = Lab(args)
        self.assertEqual(lab.measurement["holdout"]["max_slowdown_percent"], 10)
        self.assertNotIn("max_slowdown_percent", holdout_spec(2, backend="codex"))
        facts = " ".join(lab.competition_facts())
        self.assertIn("needs 2 first-round pairs solved by both bodies", facts)
        self.assertIn("more than 10% longer on 2 such pairs", facts)

    def test_mastered_levels_advance_immediately_unless_contests_are_requested(self):
        with tempfile.TemporaryDirectory() as temp:
            lab = Lab.__new__(Lab)
            lab.archive_dir, lab.generation = Path(temp) / "archive", 3
            lab.args = SimpleNamespace(track="data", trials=5, population=2, contest_mastered=False, minutes=5)
            lab.track, lab.model, lab.effort = TRACKS["data"], "gpt-6-luna", "max"
            lab.measurement = {**track_spec("data", 5, backend="codex"), "holdout": holdout_spec(3, backend="codex")}
            lab.champion = {"id": "g2-a", "digest": "aa"}
            plan = [["csv-totals", 5], ["log-counts", 2]]
            score = {"tasks": {"csv-totals": {"solved": 5, "trials": 5, "total_tokens": 700, "seconds": 9.0, "failures": []},
                               "log-counts": {"solved": 1, "trials": 1, "total_tokens": 500, "seconds": 4.0, "failures": []}}}
            for contest_mastered in (False, True):
                lab.args.contest_mastered = contest_mastered
                lab.track_state = {"mastered": ["log-counts"], "stall": 0, "history": [], "level": 1, "report": None}
                lab.note(TRACKS["data"][1], score, "check", plan)
                self.assertEqual("contest" in lab.track_state, contest_mastered)
                self.assertEqual(lab.track_state["mastered"], ["log-counts", "csv-totals"])
            contest = lab.track_state["contest"]
            self.assertEqual((lab.track_state["level"], contest["level"], contest["plan"]), (2, "csv-totals", plan))
            goal = lab.contest_goal(TRACKS["data"][1], "Read data/sales.csv ...", contest)
            self.assertIn("level 2 of", goal)
            self.assertIn("each mastered level (log-counts)", goal)
            self.assertIn("The current champion passed this check: 5 of 5 inputs solved, median 9 s and 700 tokens", goal)
            self.assertIn("wins this comparison", goal)
            lab.after_contest(TRACKS["data"][1], {"winner": None})
            self.assertNotIn("contest", lab.track_state)
            self.assertEqual(lab.track_state["history"][-1]["event"], "champion kept")
            lab.measurement.pop("holdout")
            lab.note(TRACKS["data"][2], {"tasks": {"csv-dirty": score["tasks"]["csv-totals"]}}, "check", [["csv-dirty", 5]])
            self.assertNotIn("contest", lab.track_state)  # without hidden tasks a passed level is simply mastered

    def test_unsolved_check_inputs_become_reproducible_cases_without_answers(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            lab = Lab.__new__(Lab)
            lab.archive_dir, lab.track, lab.level = root / "archive", TRACKS["data"], TRACKS["data"][4]
            lab.champion, lab.args = {"id": "seed"}, SimpleNamespace(track="data", trials=5, population=2, minutes=5)
            lab.measurement, lab.model, lab.effort = {"timeout": 60, "model": "m", "reasoning": "low"}, "g", "max"
            report = root / "measure" / "check-seed-nested-orders-1" / "nested-orders"
            for number, solved in ((1, False), (2, True)):
                trial = report / f"trial-0{number}"
                (trial / "candidate" / "single").mkdir(parents=True)
                (trial / "pair.json").write_text(json.dumps({"order": ["candidate"], "variant": 776 + number, "complete": "."}))
                (trial / "candidate" / "outcome.json").write_text(json.dumps({
                    "ok": True, "solved": solved, "wrong_outputs": ["summary.json"],
                    "differences": {"summary.json": "paid_units_by_sku.A-100 differs"}}))
                (trial / "candidate" / "single" / "summary.json").write_text('{"wrong": 1}')
            (report / "trial-03").mkdir()
            (report / "trial-03" / "pair.json").write_text(json.dumps({"order": ["candidate"], "variant": 1}))  # unfinished
            cases = lab.failed_cases("check-seed-nested-orders-1")
            self.assertEqual(cases, [{"task": "nested-orders", "variant": 777, "note": "summary.json: paid_units_by_sku.A-100 differs",
                                      "outputs": "measure/check-seed-nested-orders-1/nested-orders/trial-01/candidate/single"}])
            lab.track_state = {"level": 4, "mastered": ["log-counts"], "last_generation": None, "report": {
                "level": "nested-orders", "solved": 0, "trials": 1, "planned": 5, "seconds": None, "usd": None,
                "regressions": {}, "failures": ["nested-orders: summary.json: paid_units_by_sku.A-100 differs"], "cases": cases}}
            workspace = root / "workspace"
            workspace.mkdir()
            lab.write_failures(workspace)
            case = workspace / "lab-failures" / "1-nested-orders"
            fresh = root / "fresh"
            fresh.mkdir()
            spec = TRACKS["data"][4].make(fresh, 777)
            self.assertEqual((case / "data/orders.json").read_text(), (fresh / "data/orders.json").read_text())
            self.assertEqual((case / "body-output/summary.json").read_text(), '{"wrong": 1}')
            text = (case / "lab-failure.txt").read_text()
            self.assertIn(spec["prompt"], text)
            self.assertIn("paid_units_by_sku.A-100 differs", text)
            answer = json.dumps(spec["expected"]["summary.json"])
            self.assertFalse(any(answer in path.read_text() for path in case.rglob("*") if path.is_file()))
            goal = lab.track_goal(lab.level, "Read data/orders.json ...")
            self.assertIn("lab-failures/ in this workspace holds 1 of these unsolved inputs", goal)
            self.assertIn("The expected results are not given.", goal)

    def test_transfer_failure_replay_keeps_the_trial_paths_alongside_a_fresh_growth_example(self):
        lab = Lab.__new__(Lab)
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        lab.archive_dir, lab.track = root / "archive", TRACKS["data-transfer"]
        level = lab.track[3]  # join-orders, with two inputs and a repeated filename in the prompt
        training = root / "growth"
        growth_spec = level.make(training, "growth-18")
        failed = level.make(root / "failed", 123)
        output = next(iter(failed["expected"]))
        artifacts = root / "outputs"
        artifacts.mkdir()
        (artifacts / output).write_text("{}")
        lab.failure_cases = lambda: [{"task": level.name, "variant": 123, "note": f"{output}: missing keys",
                                      "outputs": "outputs"}]
        lab.write_failures(training)
        replay = training / "lab-failures" / f"1-{level.name}"
        self.assertIn(failed["prompt"], (replay / "lab-failure.txt").read_text())
        self.assertEqual((replay / "body-output" / output).read_text(), "{}")
        for name, contents in failed["files"].items():
            self.assertEqual((replay / name).read_bytes(), contents.encode("utf-8"))
            self.assertNotIn(name, growth_spec["files"])

    def test_track_generation_grades_children_alone_and_prefers_the_leaner_qualifier(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        lab = Lab.__new__(Lab)
        lab.archive_dir = Path(directory.name) / "archive"
        lab.backups, lab.backend, lab.publish = Path(directory.name) / "backups", "codex", lambda: None
        lab.args = SimpleNamespace(track="data", trials=5, grade_memory="256m", grade_cpus=1, parallel=1)
        lab.track, lab.measurement, lab.generation = TRACKS["data"], track_spec("data", 5, backend="codex"), 2
        for gid, source in (("g1-a", "champion"), ("g2-a", "lucky"), ("g2-b", "lean"), ("g2-c", "broken")):
            src = lab.archive_dir / gid / "src"
            src.mkdir(parents=True)
            (src / "load.lisp").write_text(source, encoding="utf-8")
            lab.save_meta({"id": gid, "generation": 1 if gid == "g1-a" else 2, "digest": copy_genome(src)})
        lab.save_champion(lab.archived_genome("g1-a"))

        def result(level_solved, regression_solved, tokens, skipped=0):
            return {"solved": level_solved + regression_solved, "trials": 5 + 2 - skipped, "total_tokens": tokens,
                    "seconds": 9.0, "tasks": {"csv-totals": {"solved": level_solved, "trials": 5},
                                              "log-counts": {"solved": regression_solved, "trials": 2 - skipped}}}

        scores = {"g2-a": result(5, 2, 900), "g2-b": result(5, 1, 400, skipped=1), "g2-c": result(4, 1, 100)}
        with patch("lab.compare_genomes", side_effect=lambda incumbent, candidate, *_, **__: (None, scores[candidate.name])) \
                as compare:
            outcome = lab.measure_generation([["csv-totals", 5], ["log-counts", 2]])
        self.assertTrue(all(call.args[0] is None for call in compare.call_args_list))
        self.assertEqual({call.kwargs["required"]["log-counts"] for call in compare.call_args_list}, {1})
        self.assertEqual(outcome["winner"]["id"], "g2-b")
        self.assertEqual([meta["id"] for meta in outcome["tested"]], ["g2-a", "g2-b", "g2-c"])
        self.assertFalse(lab.archived_genome("g2-c")["qualified"])
        self.assertEqual(json.loads((lab.archive_dir.parent / "champion.json").read_text())["id"], "g2-b")


if __name__ == "__main__":
    unittest.main()
