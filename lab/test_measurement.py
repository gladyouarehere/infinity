from collections import Counter
import json
from pathlib import Path
import shutil
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

if __package__:
    from . import measurement
else:
    import measurement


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

    def compare(self, level, trials, *, variants=None):
        return measurement.compare_genomes(*self.genomes, self.root / "report", key="unused",
                                           levels=[level], trials=trials, memory="256m", cpus=1, variants=variants)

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
            (work / ".infinity/events").write_text('{"cost":0,"seconds":0}', encoding="utf-8")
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
        self.assertEqual(candidate["tasks"]["reuse"], {"solved": 2, "trials": 2, "usd": .02, "seconds": 3})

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

    def test_missing_provider_cost_invalidates_match(self):
        with patch.object(measurement.sandbox, "run_candidate", return_value={
            "ok": False, "provider_error": False, "usd": None, "seconds": 3,
        }):
            with self.assertRaisesRegex(RuntimeError, "missing or invalid trusted metrics"):
                self.compare("5-reuse", 1)
        self.assertFalse((self.root / "report/summary.json").exists())


if __name__ == "__main__":
    unittest.main()
