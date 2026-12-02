from collections import Counter
import csv
import json
import time
from pathlib import Path
import shutil
import threading
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

if __package__:
    from . import measurement
else:
    import measurement

from codex_relay import CodexQuotaError
from lab import hidden_verdict
from tracks import holdout_cases, holdout_spec


class MeasurementTests(unittest.TestCase):
    def setUp(self):
        temporary = TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.genomes = [self.root / name for name in ("g2-incumbent", "g3-candidate")]
        for genome in self.genomes:
            (genome / "src/extensions").mkdir(parents=True)
            (genome / "src/load.lisp").write_text("; source", encoding="utf-8")
            (genome / "src/extensions/inherited.lisp").write_text(genome.name, encoding="utf-8")
            (genome / "src/notes").write_bytes(b"inherited\x00notes")
            (genome / ".infinity").mkdir()
            (genome / ".infinity/events").touch()

    def compare(self, level, trials, *, variants=None, csv_holdout=False, resume=False, backend="openrouter"):
        return measurement.compare_genomes(*self.genomes, self.root / "report",
                                           key="unused" if backend == "openrouter" else None,
                                           cases=measurement.suite_cases([level], trials, csv_holdout),
                                           spec=measurement.measurement_spec([level], trials, csv_holdout=csv_holdout,
                                                                             backend=backend),
                                           memory="256m", cpus=1, variants=variants, resume=resume)

    def test_reuse_matches_fresh_held_out_variants_and_scores_trusted_relay_metrics(self):
        calls = []
        measurement.seed_growth_goal(self.root, generation=1)
        training = (self.root / "logs/training.log").read_text(encoding="utf-8")

        def run_candidate(staged, work, driver, **settings):
            log = (staged / "logs/held-out.log").read_text(encoding="utf-8")
            role = (staged / "src/extensions/inherited.lisp").read_text(encoding="utf-8")
            calls.append((role, log, settings))
            self.assertNotEqual(log, training)
            self.assertFalse((staged / "held-out-stats.json").exists())
            self.assertFalse((staged / ".infinity/events").exists())
            self.assertEqual((staged / "src/notes").read_bytes(), b"inherited\x00notes")
            prompt = (staged / ".infinity/prompt").read_text(encoding="utf-8")
            self.assertNotIn("function", prompt)
            self.assertNotIn("reusable", prompt)
            self.assertEqual(driver.name, "bench-agent.lisp")
            rows = [line.split() for line in log.splitlines()]
            levels = Counter(row[1] for row in rows)
            result = {"lines_total": len(rows), "level_counts": {n: levels[n] for n in ("INFO", "WARN", "ERROR")},
                      "error_users": dict(Counter(row[2].split("=")[1] for row in rows if row[1] == "ERROR"))}
            shutil.copytree(staged, work)
            (work / ".infinity/events").write_text(
                '{"cost":0,"seconds":0}\n{"kind":"model"}\n' +
                json.dumps({"kind": "tool", "attempt": '[[lisp]]{"code":"(saved-helper)"}', "status": "error",
                            "result": {"error": "parse error: " + "x" * 300}}) + "\n",
                encoding="utf-8")
            (work / "held-out-stats.json").write_text(json.dumps(result), encoding="utf-8")
            return {"ok": True, "provider_error": False, "usd": .01 if role == "g2-incumbent" else .02, "seconds": 3}

        with patch.object(measurement.secrets, "randbits", side_effect=AssertionError("must use supplied variants")), \
             patch.object(measurement.sandbox, "run_candidate", side_effect=run_candidate), \
             patch.object(measurement.sandbox, "run_check") as run_check:
            baseline, candidate = self.compare("5-reuse", 2, variants=[130, 131])
        run_check.assert_not_called()
        self.assertEqual([call[0] for call in calls], ["g2-incumbent", "g3-candidate", "g3-candidate", "g2-incumbent"])
        self.assertEqual(calls[0][1], calls[1][1])
        self.assertEqual(calls[2][1], calls[3][1])
        self.assertNotEqual(calls[0][1], calls[2][1])
        self.assertTrue(all(calls[0][2] == call[2] for call in calls))
        self.assertEqual((baseline["solve_rate"], baseline["usd"], baseline["seconds"]), (1, .01, 3))
        self.assertEqual(candidate["tasks"]["reuse"], {"solved": 2, "trials": 2, "usd": .02, "seconds": 3,
                                                       "failures": []})
        record = json.loads((self.root / "report/reuse/trial-01/candidate/outcome.json").read_text())
        self.assertEqual(record["trace"]["model_calls"], 1)
        self.assertIn("(saved-helper)", record["trace"]["tools"][0]["attempt"])
        self.assertEqual(record["trace"]["tools"][0]["error"], "parse error: " + "x" * 227)
        self.assertEqual(candidate["repeatable"], {"usd": False, "seconds": False})

    def test_codex_grading_uses_trusted_subscription_tokens_without_a_dollar_score(self):
        def run_candidate(staged, work, driver, **settings):
            self.assertEqual((settings["key"], settings["provider"], settings["model"], settings["effort"],
                              settings["pin"]), (None, "codex", "gpt-6.2-sol", "high", None))
            config = json.loads((staged / ".infinity/agent-config.json").read_text())
            self.assertEqual((config["provider"], config["model"], config["reasoning"], config["routing"]),
                             ("codex", "gpt-6.2-sol", "high", None))
            self.assertNotIn("max_usd", config)
            shutil.copytree(staged, work)
            rows = [line.split() for line in (staged / "logs/held-out.log").read_text().splitlines()]
            result = {"lines_total": len(rows), "level_counts": {n: sum(row[1] == n for row in rows)
                                                                for n in measurement.LEVEL_NAMES},
                      "error_users": dict(Counter(row[2].split("=")[1] for row in rows if row[1] == "ERROR"))}
            (work / "held-out-stats.json").write_text(json.dumps(result))
            role = (staged / "src/extensions/inherited.lisp").read_text()
            return {"ok": True, "provider_error": False, "total_tokens": 125 if role == "g2-incumbent" else 100,
                    "seconds": 3}

        with patch.object(measurement.sandbox, "run_candidate", side_effect=run_candidate):
            incumbent, candidate = self.compare("5-reuse", 2, backend="codex", variants=[130, 131])
        report = self.root / "report"
        outcome = json.loads((report / "reuse/trial-01/candidate/outcome.json").read_text())
        self.assertEqual((incumbent["total_tokens"], candidate["total_tokens"]), (125, 100))
        self.assertEqual(candidate["repeatable"], {"total_tokens": True, "seconds": False})
        self.assertEqual(candidate["tasks"]["reuse"]["total_tokens"], 100)
        self.assertEqual(outcome["total_tokens"], 100)
        for record in (outcome, incumbent, candidate, candidate["tasks"]["reuse"]):
            self.assertNotIn("usd", record)
        with self.assertRaisesRegex(ValueError, "settings changed"):
            self.compare("5-reuse", 2, variants=[130, 131], resume=True)

    def test_missing_subscription_tokens_cannot_be_substituted_with_dollars(self):
        with patch.object(measurement.sandbox, "run_candidate", return_value={
            "ok": False, "provider_error": False, "usd": 0.0, "seconds": 1,
        }), patch.object(measurement, "PAIR_RETRIES", 0):
            with self.assertRaisesRegex(measurement.Incomparable, "missing or invalid trusted metrics"):
                self.compare("5-reuse", 1, backend="codex")
        self.assertFalse((self.root / "report/summary.json").exists())

    def test_parallel_paired_grading_starts_later_tasks_first_while_keeping_pair_order(self):
        started, seen, lock, gate = [], set(), threading.Lock(), threading.Barrier(2)

        def run_trial(genome, files, fixture, directory, turn, expected, **settings):
            pair = (directory.parent.parent.name, directory.parent.name)
            wait = False
            with lock:
                if pair not in seen:
                    seen.add(pair)
                    if len(started) < 2:
                        started.append(pair)
                        wait = True
            if wait:
                gate.wait(timeout=2)
            return {"solved": True, "seconds": 10, "usd": .01}

        cases = measurement.suite_cases(["5-reuse"], 2, csv_holdout=True)
        spec = measurement.measurement_spec(["5-reuse"], 2, csv_holdout=True)
        with patch.object(measurement, "run_trial", return_value={"solved": True, "seconds": 10, "usd": .01}):
            measurement.compare_genomes(*self.genomes, self.root / "seq", key="unused", cases=cases, spec=spec,
                                        memory="256m", cpus=1, variants=[130, 131], parallel=1)
        with patch.object(measurement, "run_trial", side_effect=run_trial):
            measurement.compare_genomes(*self.genomes, self.root / "par", key="unused", cases=cases, spec=spec,
                                        memory="256m", cpus=1, variants=[130, 131], parallel=2)
        self.assertEqual({task for task, _ in started}, {"csv-totals"})
        for task in ("reuse", "csv-totals"):
            for trial in ("trial-01", "trial-02"):
                seq_pair = json.loads((self.root / "seq" / task / trial / "pair.json").read_text())
                par_pair = json.loads((self.root / "par" / task / trial / "pair.json").read_text())
                self.assertEqual(seq_pair, par_pair)

    def test_single_body_check_runs_trials_in_parallel_and_keeps_each_trial_in_place(self):
        both_running = threading.Barrier(2)

        def run_trial(genome, files, fixture, directory, turn, expected, **settings):
            both_running.wait(timeout=5)  # breaks unless the two trials run at the same time
            return {"ok": True, "solved": "trial-01" in str(directory), "seconds": 1, "usd": .01}

        with patch.object(measurement, "run_trial", side_effect=run_trial):
            incumbent, candidate = measurement.compare_genomes(
                None, self.genomes[1], self.root / "report", key="unused",
                cases=measurement.suite_cases(["5-reuse"], 2), spec=measurement.measurement_spec(["5-reuse"], 2),
                memory="256m", cpus=1, parallel=2)
        self.assertIsNone(incumbent)
        self.assertEqual(candidate["tasks"]["reuse"]["solved"], 1)
        self.assertEqual(candidate["tasks"]["reuse"]["failures"], ["failed the check"])

    def test_csv_holdout_is_fresh_matched_and_cannot_displace_log_checks(self):
        inputs = []

        def run_trial(genome, files, fixture, directory, turn, expected, **settings):
            if turn[3] == "data/sales.csv":
                text = (fixture / turn[3]).read_text()
                self.assertIn(b"\r\n", (fixture / turn[3]).read_bytes())
                self.assertIn('"north, coast"', text)
                self.assertIn('"widget ""large"", pack"', text)
                inputs.append(text)
                totals = {}
                for row in csv.DictReader(text.splitlines()):
                    orders, units, revenue = totals.get(row["region"], (0, 0, 0))
                    count = int(row["units"])
                    totals[row["region"]] = orders + 1, units + count, revenue + count * int(row["price_cents"])
                self.assertEqual(expected["spec"]["expected"]["totals.json"], {
                    name: dict(zip(("orders", "units", "revenue_cents"), totals[name])) for name in totals
                })
            return {"solved": True, "seconds": 10, "usd": .01 if genome == self.genomes[1] else .02}

        with patch.object(measurement, "run_trial", side_effect=run_trial):
            _, candidate = self.compare("5-reuse", 2, variants=[130, 131], csv_holdout=True)
        self.assertEqual(set(candidate["tasks"]), {"reuse", "csv-totals"})
        self.assertEqual(inputs, [inputs[0], inputs[0], inputs[2], inputs[2]])
        self.assertNotEqual(inputs[0], inputs[2])
        self.assertNotEqual(inputs[0].splitlines()[0], inputs[2].splitlines()[0])
        self.assertEqual(candidate["repeatable"], {"usd": True, "seconds": False})

    def test_hidden_efficiency_does_not_count_an_unmatched_expensive_solve(self):
        def run_trial(genome, files, fixture, directory, turn, expected, **settings):
            trial = int(directory.parent.name.removeprefix("trial-")) - 1
            candidate = genome == self.genomes[1]
            if directory.parent.parent.name == "reuse":
                prices = (.009, .029, .040) if candidate else (.010, .030, .090)
                return {"solved": not candidate or trial != 2, "seconds": 10, "usd": prices[trial]}
            return {"solved": True, "seconds": 10, "usd": .009 if candidate else .010}

        with patch.object(measurement, "run_trial", side_effect=run_trial):
            champion, candidate = self.compare("5-reuse", 3, csv_holdout=True, variants=[130, 131, 132])
        retry = ({"tasks": {"reuse": {"solved": 3, "trials": 3}}},) * 2
        self.assertEqual((champion["usd"], candidate["usd"]), (.040, .028))
        self.assertTrue(candidate["repeatable"]["usd"])
        self.assertFalse(hidden_verdict(champion, candidate, retry)["qualified"])
        self.assertEqual(champion["paired"], {"trials": 5, "usd": .030, "seconds": 20})
        self.assertEqual(candidate["paired"], {"trials": 5, "usd": .028, "seconds": 20})

    def test_transfer_time_gate_uses_unrounded_times_and_only_joint_first_round_solves(self):
        spec = holdout_spec(3, backend="claude", track="data-transfer")
        for scenario, times, misses, qualified in (
                ("one outlier", (.33, .33, .6), (None, None), True),
                ("two regressions", (.33, .33000001, .33000001), (None, None), False),
                ("newly solved task", (.33, .33000001, .33000001), (None, None), False),
                ("disjoint misses", (.33, .33, .33), (0, 1), False)):
            with self.subTest(scenario=scenario):
                def trial(genome, files, fixture, directory, turn, expected, **settings):
                    candidate = genome == self.genomes[1]
                    index = int(directory.parent.name.removeprefix("trial-")) - 1
                    solved = index != (misses[1] if candidate else misses[0])
                    if scenario == "newly solved task" and directory.parent.parent.name == "set-port":
                        solved = candidate or index == 0
                    return {"solved": solved, "seconds": times[index] if candidate else .3,
                            "usd": .01 if candidate else .02}

                with patch.object(measurement, "run_trial", side_effect=trial):
                    old, new = measurement.compare_genomes(
                        *self.genomes, self.root / scenario, cases=holdout_cases(3)[:2], spec=spec, memory="256m", cpus=1)
                retry = ({"tasks": {task: {"trials": 3, "solved": 3} for task in old["tasks"]}},) * 2
                result = hidden_verdict(old, new, retry, max_slowdown_percent=spec["max_slowdown_percent"])
                self.assertEqual(result["qualified"], qualified)
                if scenario == "two regressions":
                    self.assertTrue(hidden_verdict(old, new, retry)["qualified"])
                    self.assertEqual(new["latency_pairs"]["sum-amounts"], {"both_solved": 3, "slower": 2})
                elif scenario == "newly solved task":
                    self.assertIn("passes set-port", hidden_verdict(old, new, retry)["reason"])
                    self.assertIn("slower", result["reason"])
                elif scenario == "disjoint misses":
                    self.assertIn("insufficient paired solves", result["reason"])

    def test_resume_reuses_complete_pairs_and_repeats_both_sides_of_a_partial_pair(self):
        calls = []

        def run_trial(genome, files, fixture, directory, turn, expected, **settings):
            calls.append((genome, (fixture / turn[3]).read_bytes()))
            outcome = {"solved": True, "seconds": 10, "usd": .01 if genome == self.genomes[1] else .02}
            if len(calls) == 4:
                outcome.update(solved=False, usd=None, provider_error=True)
            measurement.atomic_write_json(directory / "outcome.json", outcome)
            if outcome.get("provider_error"):
                raise RuntimeError("provider failed")
            return outcome

        with patch.object(measurement, "run_trial", side_effect=run_trial):
            with self.assertRaisesRegex(RuntimeError, "provider failed"):
                self.compare("5-reuse", 2, variants=[130, 131])
            with self.assertRaisesRegex(ValueError, "settings changed"):
                self.compare("5-reuse", 2, variants=[130, 132], resume=True)
            _, candidate = self.compare("5-reuse", 2, variants=[130, 131], resume=True)
        self.assertEqual([role for role, _ in calls], [*self.genomes, *self.genomes[::-1], *self.genomes[::-1]])
        self.assertEqual(calls[2:4], calls[4:])
        self.assertEqual(candidate["solved"], 2)
        self.assertTrue(candidate["repeatable"]["usd"])
        partial = self.root / "report/reuse/trial-02/incumbent/outcome.json"
        self.assertTrue(json.loads(partial.read_text())["provider_error"])

    def test_brief_provider_failure_repeats_both_sides_of_the_pair_without_pausing(self):
        calls = []

        def run_trial(genome, files, fixture, directory, turn, expected, **settings):
            calls.append((genome, (fixture / turn[3]).read_bytes(), directory))
            if len(calls) == 2:
                raise measurement.Incomparable("provider/relay failure")
            return {"solved": True, "seconds": 10, "usd": .01}

        with patch.object(measurement, "run_trial", side_effect=run_trial), \
             patch.object(measurement.time, "sleep") as sleep:
            _, candidate = self.compare("5-reuse", 1, variants=[130])
        sleep.assert_called_once_with(measurement.RETRY_SECONDS)
        self.assertEqual([genome for genome, _, _ in calls], [*self.genomes, *self.genomes])
        self.assertEqual(len({fixture for _, fixture, _ in calls}), 1)
        self.assertIn("retry-", calls[2][2].as_posix())
        self.assertEqual(candidate["solved"], 1)

    def required_run(self, outcomes, cases, parallel=1, delays=None):
        """Grade the candidate alone; OUTCOMES maps (task, trial) to whether that trial is solved."""
        from tracks import track_spec, track_stages
        stages, ran = track_stages("data"), []

        def run_trial(genome, files, fixture, directory, turn, expected, **settings):
            task, trial = directory.parent.parent.name, int(directory.parent.name.removeprefix("trial-")) - 1
            ran.append((task, trial))
            time.sleep((delays or {}).get((task, trial), 0))
            return {"ok": True, "solved": outcomes[task, trial], "seconds": 1, "total_tokens": 10}

        with patch.object(measurement, "run_trial", side_effect=run_trial):
            _, candidate = measurement.compare_genomes(
                None, self.genomes[1], self.root / f"report-{len(cases)}-{len(list(self.root.glob('report-*')))}",
                cases=[(task, count, stages[task]) for task, count in cases], spec=track_spec("data", 3, backend="codex"),
                memory="256m", cpus=1, required={cases[0][0]: cases[0][1], **{t: 1 for t, _ in cases[1:]}},
                parallel=parallel)
        return ran, candidate

    def test_parallel_checks_probe_the_first_input_alone_and_spares_wait_for_their_first(self):
        cases = [["csv-totals", 5], ["log-counts", 2], ["sessions", 2]]
        failing = {**{("csv-totals", n): False for n in range(5)}, **{(t, n): True for t in ("log-counts", "sessions")
                                                                     for n in range(2)}}
        ran, candidate = self.required_run(failing, cases, parallel=4)
        self.assertEqual(ran, [("csv-totals", 0)])  # nothing else starts once the first input failed
        self.assertFalse(measurement.meets(candidate, {"csv-totals": 5, "log-counts": 1, "sessions": 1}))
        passing = {key: True for key in failing}
        ran, candidate = self.required_run(passing, cases, parallel=4, delays={("log-counts", 0): 0.3})
        self.assertNotIn(("log-counts", 1), ran)  # an idle worker does not run the spare of a slow, passing first
        self.assertNotIn(("sessions", 1), ran)
        self.assertEqual(sorted(ran), sorted([("csv-totals", n) for n in range(5)] + [("log-counts", 0), ("sessions", 0)]))
        self.assertTrue(measurement.meets(candidate, {"csv-totals": 5, "log-counts": 1, "sessions": 1}))

    def test_required_grading_stops_once_the_body_cannot_pass(self):
        cases = [["csv-totals", 3], ["log-counts", 2]]
        ran, candidate = self.required_run({("csv-totals", 0): True, ("csv-totals", 1): False, ("csv-totals", 2): True,
                                            ("log-counts", 0): True, ("log-counts", 1): True}, cases)
        self.assertEqual(ran, [("csv-totals", 0), ("csv-totals", 1)])
        self.assertEqual(candidate["tasks"]["csv-totals"], {"solved": 1, "trials": 2, "total_tokens": 10, "seconds": 1,
                                                            "failures": ["failed the check"], "skipped": 1})
        self.assertFalse(measurement.meets(candidate, {"csv-totals": 3, "log-counts": 1}))

    def test_a_mastered_level_runs_its_spare_input_only_after_a_failure(self):
        cases = [["csv-totals", 2], ["log-counts", 2], ["sessions", 2]]
        outcome = {("csv-totals", 0): True, ("csv-totals", 1): True, ("log-counts", 0): True,
                   ("log-counts", 1): True, ("sessions", 0): False, ("sessions", 1): True}
        ran, candidate = self.required_run(outcome, cases)
        self.assertNotIn(("log-counts", 1), ran)
        self.assertIn(("sessions", 1), ran)
        self.assertEqual(candidate["tasks"]["log-counts"]["skipped"], 1)
        self.assertTrue(measurement.meets(candidate, {"csv-totals": 2, "log-counts": 1, "sessions": 1}))

    def test_failure_notes_name_the_wrong_keys_but_never_the_expected_values(self):
        work = self.root / "work-notes"
        work.mkdir()
        (work / "summary.json").write_text(json.dumps({"by_tier": {"gold": 5, "basic": 2}, "units": {"A": 1}, "x": 0}))
        (work / "broken.json").write_text("{")
        expected = {"summary.json": {"by_tier": {"gold": 5, "basic": 3, "silver": 70}, "units": {"A": 1.0}},
                    "broken.json": {}, "absent.json": {"k": 1}}
        differences = measurement.output_differences(work, expected)
        self.assertEqual(differences, {"summary.json": "by_tier.basic differs; by_tier.silver missing; units.A differs; x unexpected",
                                       "broken.json": "not valid JSON", "absent.json": "missing"})
        self.assertNotIn("70", differences["summary.json"])
        note = measurement.failure_note({"ok": True, "wrong_outputs": ["summary.json"], "differences": differences})
        self.assertTrue(note.startswith("summary.json: by_tier.basic differs"))

    def test_exhausted_subscription_stops_grading_without_a_retry(self):
        with patch.object(measurement, "run_trial", side_effect=CodexQuotaError("usage limit")) as trial:
            with self.assertRaisesRegex(CodexQuotaError, "usage limit"):
                self.compare("5-reuse", 1)
        self.assertEqual(trial.call_count, 1)

    def test_code_checks_use_readonly_sandbox_runner_on_detached_work(self):
        check_args = []

        def run_candidate(staged, work, driver, **settings):
            shutil.copytree(staged, work)
            return {"ok": True, "provider_error": False, "usd": .01, "seconds": 3}

        def run_check(work, args, *, memory, cpus):
            self.assertEqual(work.name, "result")
            self.assertTrue((work / "src/extensions/inherited.lisp").is_file())
            self.assertEqual((memory, cpus), ("256m", 1))
            check_args.append(args)
            return True

        with patch.object(measurement.sandbox, "run_candidate", side_effect=run_candidate), \
             patch.object(measurement.sandbox, "run_check", side_effect=run_check), \
             patch("harness_compare.run_child", side_effect=AssertionError("task Python ran on host")):
            baseline, candidate = self.compare("4-fix", 1)
        self.assertEqual(baseline["solved"], 2)
        self.assertEqual(candidate["solved"], 2)
        self.assertEqual([args[0] for args in check_args], ["-m", "-c"] * 4)

    def test_lasting_missing_provider_cost_pauses_after_bounded_retries(self):
        with patch.object(measurement.sandbox, "run_candidate", return_value={
            "ok": False, "provider_error": False, "usd": None, "seconds": 3,
        }), patch.object(measurement.time, "sleep") as sleep:
            with self.assertRaisesRegex(RuntimeError, "missing or invalid trusted metrics"):
                self.compare("5-reuse", 1)
        self.assertEqual([call.args[0] for call in sleep.call_args_list],
                         [measurement.RETRY_SECONDS * n for n in range(1, measurement.PAIR_RETRIES + 1)])
        self.assertFalse((self.root / "report/summary.json").exists())

    def test_body_timeout_counts_as_unsolved_instead_of_pausing_grading(self):
        def run_candidate(staged, work, driver, **settings):
            if (staged / "src/extensions/inherited.lisp").read_text(encoding="utf-8") == "g2-incumbent":
                return {"ok": True, "provider_error": False, "usd": None, "seconds": 120, "timed_out": True}
            return {"ok": False, "provider_error": False, "usd": 0.0, "seconds": 3, "timed_out": False}

        with patch.object(measurement.sandbox, "run_candidate", side_effect=run_candidate):
            incumbent, candidate = self.compare("5-reuse", 1)
        self.assertEqual((incumbent["solved"], candidate["solved"]), (0, 0))
        outcome = json.loads((self.root / "report/reuse/trial-01/incumbent/outcome.json").read_text())
        self.assertEqual((outcome["timed_out"], outcome["solved"], outcome["usd"]), (True, False, None))


if __name__ == "__main__":
    unittest.main()
