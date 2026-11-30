import unittest

from curriculum import judge, parity_gaps


def agg(solved=10, trials=10, calls=4, usd=0.001, seconds=5.0):
    return {"trials": trials, "solved": solved, "median_model_calls": calls, "median_usd": usd,
            "median_seconds": seconds}


class CurriculumTests(unittest.TestCase):
    def test_judge_keeps_only_generalizing_gains_in_cost_or_time(self):
        ref = {"train": agg(), "hold": agg()}
        self.assertEqual(judge(ref, None, "train")[0], "reference")
        self.assertEqual(judge({"train": agg(usd=0.0008), "hold": agg()}, ref, "train")[0], "keep")
        # A cheaper train task bought with a costlier holdout or a lost trial is not a gain.
        self.assertEqual(judge({"train": agg(usd=0.0005), "hold": agg(usd=0.0012)}, ref, "train")[0], "revert")
        self.assertEqual(judge({"train": agg(usd=0.0005), "hold": agg(solved=9)}, ref, "train")[0], "revert")
        self.assertEqual(judge({"train": agg(usd=0.00095), "hold": agg()}, ref, "train")[0], "revert")
        self.assertEqual(judge({"train": agg(seconds=4.0), "hold": agg()}, ref, "train")[0], "keep")
        self.assertEqual(judge({"train": agg(seconds=4.0, usd=0.0011), "hold": agg()}, ref, "train")[0], "revert")
        # Model calls are reported, never judged: fewer calls at the same cost and time are no gain.
        self.assertEqual(judge({"train": agg(calls=2), "hold": agg()}, ref, "train")[0], "revert")
        # Solve rates compare across different trial counts; a newly solved task counts as a gain.
        failing = {"train": agg(solved=0, usd=None), "hold": agg()}
        self.assertEqual(judge({"train": agg(solved=1, trials=2), "hold": agg()}, failing, "train")[0], "keep")
        self.assertEqual(judge(failing, failing, "train")[0], "revert")

    def test_level_is_finished_only_when_omp_is_matched_on_time_and_cost(self):
        omp = {"train": agg(), "hold": agg()}
        self.assertEqual(parity_gaps({"train": agg(), "hold": agg(calls=9)}, omp), [])
        self.assertEqual(parity_gaps({"train": agg(), "hold": agg(seconds=6.0)}, omp), ["hold: seconds 6.0 vs OMP 5.0"])
        self.assertTrue(parity_gaps({"train": agg(usd=0.002), "hold": agg()}, omp))
        self.assertTrue(parity_gaps({"train": agg(solved=9), "hold": agg()}, omp))
        self.assertEqual(parity_gaps({"train": agg()}, {}), ["no OMP baseline"])


if __name__ == "__main__":
    unittest.main()
