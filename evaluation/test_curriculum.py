import unittest

from curriculum import judge, parity_gaps


def agg(solved=10, trials=10, calls=4, usd=0.001, seconds=5.0):
    return {"trials": trials, "solved": solved, "median_model_calls": calls, "median_usd": usd,
            "median_seconds": seconds}


class CurriculumTests(unittest.TestCase):
    def test_judge_keeps_only_generalizing_gains(self):
        ref = {"train": agg(calls=6), "hold": agg(calls=4)}
        self.assertEqual(judge(ref, None, "train")[0], "reference")
        self.assertEqual(judge({"train": agg(calls=4), "hold": agg(calls=4)}, ref, "train")[0], "keep")
        # Fewer train calls bought with a holdout regression or a lost trial is not a gain.
        self.assertEqual(judge({"train": agg(calls=3), "hold": agg(calls=5)}, ref, "train")[0], "revert")
        self.assertEqual(judge({"train": agg(calls=3), "hold": agg(solved=4)}, ref, "train")[0], "revert")
        self.assertEqual(judge({"train": agg(calls=6, seconds=4.0), "hold": agg()}, ref, "train")[0], "keep")
        self.assertEqual(judge({"train": agg(calls=6, usd=0.0008), "hold": agg()}, ref, "train")[0], "keep")
        self.assertEqual(judge({"train": agg(calls=6, usd=0.00095), "hold": agg()}, ref, "train")[0], "revert")
        # Solve rates compare across different trial counts; a newly solved task counts as a gain.
        failing = {"train": agg(solved=0, calls=None), "hold": agg()}
        self.assertEqual(judge({"train": agg(solved=1, trials=2, calls=9), "hold": agg()}, failing, "train")[0],
                         "keep")
        self.assertEqual(judge(failing, failing, "train")[0], "revert")

    def test_level_is_finished_only_when_omp_is_matched_on_calls_time_and_cost(self):
        omp = {"train": agg(calls=4), "hold": agg(calls=3)}
        self.assertEqual(parity_gaps({"train": agg(calls=4), "hold": agg(calls=3)}, omp), [])
        self.assertEqual(parity_gaps({"train": agg(calls=4), "hold": agg(calls=4)}, omp),
                         ["hold: model calls 4 vs OMP 3"])
        self.assertTrue(parity_gaps({"train": agg(calls=4, seconds=6.0), "hold": agg(calls=3)}, omp))
        self.assertTrue(parity_gaps({"train": agg(calls=4, usd=0.002), "hold": agg(calls=3)}, omp))
        self.assertTrue(parity_gaps({"train": agg(solved=9, calls=2), "hold": agg(calls=3)}, omp))
        self.assertEqual(parity_gaps({"train": agg(calls=1)}, {}), ["no OMP baseline"])


if __name__ == "__main__":
    unittest.main()
