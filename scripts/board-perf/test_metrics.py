import unittest

from measure import validate, validate_rapid
from metrics import compare, idle, latency, quantile


class MetricsTests(unittest.TestCase):
    def test_quantiles_and_units(self):
        self.assertEqual(quantile([30, 10, 20], .5), 20)
        self.assertEqual(quantile([10, 20, 30], .95), 29)
        self.assertEqual(latency(10, 1_000_010, ["North", "A"], ["North", "A"]), 1)
        self.assertEqual(
            idle([[0, 100, 3], [500_000_000, 50_000_100, 5], [1_000_000_000, 250_000_100, 7]], (1, 1)),
            {"cpu_pct": 25, "rss_median_bytes": 5, "rss_peak_bytes": 7, "seconds": 1},
        )

    def test_mach_cpu_ticks_use_host_timebase(self):
        points = [[0, 20, 1], [1_000_000_000, 12_000_020, 1]]
        self.assertEqual(idle(points, (125, 3))["cpu_pct"], 50)

    def test_bad_readings(self):
        for points in ([], [[0, 0, 1]], [[1, 0, 1], [1, 1, 1]], [[0, 2, 1], [2, 1, 1]],
                       [[0, 0, 0], [1, 1, 1]], [[0, 0, 3], [1, 1, 5], [2, 2]]):
            with self.subTest(points=points), self.assertRaises(ValueError):
                idle(points, (1, 1))
        for start, end in ((0, None), (10, 9), (0, float("inf"))):
            with self.assertRaises(ValueError):
                latency(start, end, ["A"], ["A"])

    def test_wrong_project_or_card(self):
        for actual in (["South", "A"], ["North", "B"], ["North"], []):
            with self.assertRaises(ValueError):
                latency(0, 1, ["North", "A"], actual)

    def test_incomplete_or_mismatched_run(self):
        launch = {"action": "launch", "index": 0, "start_ns": 50, "end_ns": 100,
                  "observed": ["Billing", "Mobile"]}
        select = {"action": "select", "index": 0, "start_ns": 100, "end_ns": 150,
                  "observed": ["Billing", "sample-92"]}
        detail = {"action": "detail", "index": 0, "start_ns": 150, "end_ns": 200,
                  "observed": ["Billing", "sample-92", "0"]}
        quiet = {"action": "idle", "points": [[500, 50, 10], [1_000_000_500, 500, 20]]}
        self.assertEqual(validate([launch, select, detail, quiet], "sample", 1, 1, [], (1, 1))["idle"]["board_reads"], 0)
        for invalid in (
            [launch, detail, quiet],
            [launch, select, detail],
            [launch, select | {"observed": ["Mobile", "sample-93"]}, detail, quiet],
            [launch, select, detail | {"observed": ["Billing", "sample-92", "-1"]}, quiet],
            [launch, select, detail | {"start_ns": 120}, quiet],
        ):
            with self.subTest(invalid=invalid), self.assertRaises(ValueError):
                validate(invalid, "sample", 1, 1, [], (1, 1))

    def test_rapid_selection_checks_app_events_before_final_cards(self):
        events = [
            {"action": "rapid-press", "index": 0, "start_ns": 1_000_000, "end_ns": 5_000_000, "observed": ["Billing"]},
            {"action": "rapid-press", "index": 1, "start_ns": 6_000_000, "end_ns": 9_000_000, "observed": ["Mobile"]},
            {"action": "rapid-press", "index": 2, "start_ns": 10_000_000, "end_ns": 13_000_000, "observed": ["Billing"]},
            {"action": "rapid-final", "index": 0, "start_ns": 14_000_000, "end_ns": 25_000_000,
             "observed": ["Billing", "sample-92"]},
        ]
        logs = ["0 project-selected|Mobile", "3000000 project-selected|Billing",
                "7000000 project-selected|Mobile", "11000000 project-selected|Billing"]
        self.assertEqual(validate_rapid(events, "sample", logs), [2, 6, 10])
        with self.assertRaises(ValueError):
            validate_rapid(events, "sample", logs[:2] + logs[3:])
        with self.assertRaises(ValueError):
            validate_rapid(events, "sample", logs[:3] + ["26000000 project-selected|Billing"])

    def test_incomparable_inputs(self):
        baseline = {"configuration": "release", "fixture": "large-v1", "cards": 1200}
        compare(baseline, baseline)
        for change in ({"configuration": "debug"}, {"fixture": "large-v2"}, {"cards": 1199}):
            with self.assertRaises(ValueError):
                compare(baseline, baseline | change)


if __name__ == "__main__":
    unittest.main()
