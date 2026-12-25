import math
import runpy
import unittest
from pathlib import Path

stats = runpy.run_path(Path(__file__).with_name("cmp-stats.py"))
compare = stats["perform_pairwise_tests"]


class CompareStatsTest(unittest.TestCase):
    def test_gc_rounding(self):
        # Real aarch64-darwin chunks at four-decimal rounding boundaries.
        before = [5.313, 1.8780000000000001, 0.598, 1.12]
        after = [4.005, 2.238, 0.621, 1.312]
        result = compare(
            {str(i): {"time.gc": v} for i, v in enumerate(before)},
            {str(i): {"time.gc": v} for i, v in enumerate(after)},
        )
        self.assertEqual(
            result.to_markdown(False).splitlines()[-1],
            "| time.gc  |        2.2272 |       2.0440 |     -0.1832 |            3.8849 |    0.6636 |  -0.4808 |",
        )
        eight = [5.313, 1.8780000000000001, 0.598, 0.598, 1.12, 1.298, 1.063, 1.518]
        self.assertEqual(format(stats["mean"](eight), ".4f"), "1.6733")

    def test_overflowing_variance(self):
        result = compare(
            {"a": {"x": 1}, "b": {"x": 2}},
            {"a": {"x": 1e155}, "b": {"x": 2}},
        )
        self.assertEqual(result.updated[0].t_stat, 0)
        self.assertEqual(result.updated[0].p_value, 1)
        self.assertTrue(result.to_markdown(False).endswith("|    1.0000 | -        |"))

    def test_two_sided_probability(self):
        # Reference values from 2 * scipy.stats.t.sf(2, df).
        probability = stats["student_t_p_value"]
        for df, expected in [
            (1, 0.2951672353008665),
            (2, 0.18350341907227397),
            (3, 0.13932596855884305),
            (10, 0.07338803477074037),
            (41, 0.052154362786918936),
            (100, 0.04821217873113365),
        ]:
            with self.subTest(df=df):
                for t in (2, -2):
                    self.assertAlmostEqual(probability(t, df), expected, delta=1e-10)
                self.assertEqual(probability(0, df), 1)
        # With one degree of freedom the distribution is Cauchy.
        self.assertAlmostEqual(
            probability(1e-8, 1), 1 - 2 * math.atan(1e-8) / math.pi, delta=1e-10
        )

    def test_missing_and_unchanged(self):
        result = compare(
            {"a": {"x": 0, "y": 1}, "b": {"x": 1}},
            {"a": {"x": 1e-8}, "c": {"x": 2}},
        )
        self.assertEqual(result.updated, [])
        self.assertEqual(len(result.equivalent), 1)
        self.assertIn("x[^x]", result.to_markdown(True))
        self.assertEqual(compare({}, {}).to_markdown(False), "")

    def test_nonfinite(self):
        result = compare(
            {"a": {"x": 0, "y": 0}, "b": {"x": 0, "y": 1}},
            {"a": {"x": 1, "y": math.nan}, "b": {"x": -1, "y": math.inf}},
        )
        x, y = result.updated
        self.assertTrue(math.isnan(x.mean_pct_change))
        self.assertEqual(x.p_value, 1)
        self.assertTrue(math.isnan(y.p_value))
        self.assertTrue(math.isnan(y.t_stat))

    def test_markdown(self):
        result = compare(
            {
                "0": {"gc.cycles": 1, "time.cpu": 1, "time.gc": 0, "single": 5},
                "1": {"gc.cycles": 1, "time.cpu": 2, "time.gc": 0},
            },
            {
                "0": {"gc.cycles": 1, "time.cpu": 2, "time.gc": 1, "single": 3},
                "1": {"gc.cycles": 1, "time.cpu": 5, "time.gc": 1},
            },
        )
        self.assertEqual(
            result.to_markdown(False),
            """\
## Unchanged values

| metric    |   value |
|-----------|---------|
| gc.cycles |       1 |

## Updated values

| metric   |   mean_before |   mean_after |   mean_diff |   mean_pct_change |   p_value |   t_stat |
|----------|---------------|--------------|-------------|-------------------|-----------|----------|
| time.cpu |        1.5000 |       3.5000 |      2.0000 |          125.0000 |    0.2952 |   2.0000 |
| time.gc  |        -      |       1.0000 |      1.0000 |          inf      |    -      | inf      |
| single   |        5.0000 |       3.0000 |     -2.0000 |          -40.0000 |    -      |   -      |
""".rstrip(),
        )


if __name__ == "__main__":
    unittest.main()
