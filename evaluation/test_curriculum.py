import unittest

from curriculum import at_parity, judge


def agg(solved=5, trials=5, calls=4, usd=0.001):
    return {"trials": trials, "solved": solved, "median_model_calls": calls, "median_usd": usd}


class CurriculumTests(unittest.TestCase):
    def test_judge_keeps_only_generalizing_gains(self):
        ref = {"train": agg(calls=6), "hold": agg(calls=4)}
        self.assertEqual(judge(ref, None, "train")[0], "reference")
        self.assertEqual(judge({"train": agg(calls=4), "hold": agg(calls=4)}, ref, "train")[0], "keep")
        # Fewer train calls bought with a holdout regression or a lost trial is not a gain.
        self.assertEqual(judge({"train": agg(calls=3), "hold": agg(calls=5)}, ref, "train")[0], "revert")
        self.assertEqual(judge({"train": agg(calls=3), "hold": agg(solved=4)}, ref, "train")[0], "revert")
        self.assertEqual(judge({"train": agg(calls=6), "hold": agg(calls=4)}, ref, "train")[0], "revert")
        self.assertEqual(judge({"train": agg(calls=6, usd=0.0008), "hold": agg()}, ref, "train")[0], "keep")
        self.assertEqual(judge({"train": agg(calls=6, usd=0.00095), "hold": agg()}, ref, "train")[0], "revert")
        # Solve rates compare across different trial counts; a newly solved task counts as a gain.
        failing = {"train": agg(solved=0, calls=None), "hold": agg()}
        self.assertEqual(judge({"train": agg(solved=1, trials=2, calls=9), "hold": agg()}, failing, "train")[0],
                         "keep")
        self.assertEqual(judge(failing, failing, "train")[0], "revert")

    def test_parity_needs_every_trial_solved_within_omp_calls(self):
        omp = {"train": agg(calls=4), "hold": agg(calls=3)}
        self.assertTrue(at_parity({"train": agg(calls=4), "hold": agg(calls=3)}, omp))
        self.assertFalse(at_parity({"train": agg(calls=4), "hold": agg(calls=4)}, omp))
        self.assertFalse(at_parity({"train": agg(solved=4, calls=2), "hold": agg(calls=3)}, omp))
        self.assertFalse(at_parity({"train": agg(calls=1)}, {}))


if __name__ == "__main__":
    unittest.main()
