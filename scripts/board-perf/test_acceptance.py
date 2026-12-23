import unittest

from acceptance import (LATENCIES, MOVE, REPETITIONS, UPDATE_SECONDS, action_metrics, apply_cf515_waiver, expectations,
                        mass_fingerprint, paired_summary, report_exit_code, status_metrics, status_verdict, verdict)
from measure import validate


def measurements(sample, large):
    def sides(value):
        keys = ("launch/first", "select/first", "select/repeat", "detail/first", "detail/repeat")
        return {"baseline": {key: [100] for key in keys},
                "candidate": {key: [value] for key in keys}}
    return {"sample": sides(sample), "large": sides(large)}


class AcceptanceTests(unittest.TestCase):
    def test_both_masses_must_reach_one_tenth_even_if_every_action_improves(self):
        for sample, large, expected in ((11, 20, (False, False)), (10, 11, (True, False)),
                                        (11, 10, (False, True)), (10, 9, (True, True)),
                                        (10, 10, (True, True))):
            with self.subTest(sample=sample, large=large):
                results = verdict(measurements(sample, large), ("S1", "S2", "S3"))
                self.assertTrue(all(rows[scenario]["pass"] for rows in results.values()
                                    for scenario in ("S1", "S2", "S3")))
                self.assertEqual(tuple(row["one_tenth"]["pass"] for row in results.values()), expected)
                report = {"masses": tuple(results), "scenarios": tuple(LATENCIES),
                          "verdicts": results, "invalid_trials": []}
                self.assertEqual(report_exit_code(report), int(not all(expected)))

    def test_cf515_waiver_applies_only_to_the_approved_series_and_masses(self):
        for first, repeat, large_first, expected in ((123, 90, 90, 0), (123.001, 90, 90, 1),
                                                      (123, 100, 90, 1), (123, 90, 100, 1)):
            with self.subTest(first=first, repeat=repeat, large_first=large_first):
                samples = measurements(90, 90)
                samples["sample"]["candidate"].update({"select/first": [first], "select/repeat": [repeat]})
                samples["large"]["candidate"]["select/first"] = [large_first]
                results = verdict(samples, tuple(LATENCIES))
                report = {"masses": tuple(results), "scenarios": tuple(LATENCIES),
                          "verdicts": results, "invalid_trials": []}
                apply_cf515_waiver(report)
                self.assertEqual(report_exit_code(report), expected)
                for mass in results.values():
                    self.assertTrue(mass["one_tenth"]["waived"])
                    self.assertFalse(mass["one_tenth"]["threshold_met"])
                self.assertFalse(results["sample"]["S2"]["actions"]["select/first"]["pass"])

    def test_cf515_waiver_preserves_status_idle_and_local_verdicts(self):
        scenarios = (*LATENCIES, "S4", "S5")
        results = verdict(measurements(90, 90) | {"local": measurements(90, 90)["large"]},
                          tuple(LATENCIES))
        results["large"]["S4"] = {"pass": False}
        results["large"]["S5"] = {"pass": False}
        report = {"masses": tuple(results), "scenarios": scenarios, "verdicts": results, "invalid_trials": []}
        apply_cf515_waiver(report)
        for scenario in ("S4", "S5"):
            self.assertFalse(results["large"][scenario]["pass"])
        self.assertFalse(results["local"]["one_tenth"]["pass"])

    def test_incomplete_report_cannot_pass_even_when_all_reported_rows_pass(self):
        scenarios = (*LATENCIES, "S4", "S5")
        results = verdict(measurements(10, 9), tuple(LATENCIES))
        results["large"]["S4"] = {"pass": True}
        for mass in results.values():
            mass["S5"] = {"pass": True}
        report = {"masses": ("sample", "large"), "scenarios": scenarios,
                  "verdicts": results, "invalid_trials": []}
        self.assertEqual(report_exit_code(report), 0)
        self.assertEqual(report_exit_code(report | {"invalid_trials": ["large-run-1"]}), 2)
        del results["large"]["one_tenth"]
        self.assertEqual(report_exit_code(report), 2)
        del results["large"]
        self.assertEqual(report_exit_code(report), 2)

    def test_rounding_cannot_make_a_failing_ratio_pass(self):
        row = paired_summary([100], [10.001])
        self.assertEqual(f'{row["ratio"]:.2f}', "0.10")
        self.assertFalse(row["at_most_one_tenth"])
        self.assertTrue(paired_summary([101], [10.1])["at_most_one_tenth"])

    def test_each_action_can_determine_the_verdict_on_either_side_of_the_limit(self):
        for key in (key for series in LATENCIES.values() for key in series):
            for value, passed in ((8, True), (11, False)):
                with self.subTest(series=key, value=value):
                    samples = measurements(20, 20)
                    for mass in samples.values():
                        mass["candidate"][key] = [value]
                    results = verdict(samples, tuple(LATENCIES))
                    for result in results.values():
                        self.assertEqual(result["one_tenth"], {"action": key, "ratio": value / 100, "pass": passed})

    def test_missing_description_or_comments_marker_fails(self):
        content, alternate = expectations("sample", None)
        events = [{"action": "launch"}]
        for index in range(REPETITIONS):
            events.extend(({"action": "select"},
                           {"action": "detail", "description_ns": 3 + index, "comments_ns": 4 + index}))
            if index < 2:
                card = ("sample-92", "sample-93")[index]
                events.append({"action": "content", "card": card, "description": content[card]["description"],
                               "comments": content[card]["comments"]})
        events.append({"action": "idle"})
        for key in ("description_ns", "comments_ns"):
            with self.subTest(marker=key):
                timestamp = events[2].pop(key)
                with self.assertRaisesRegex(ValueError, "missing description or comments marker"):
                    action_metrics(events, "sample", 1, [], (1, 1), content, alternate, False, [])
                events[2][key] = timestamp

    def test_measurements_must_be_paired_and_improve(self):
        for a, b in (([], []), ([1, 2], [1]), ([0], [1])):
            with self.assertRaises(ValueError):
                paired_summary(a, b)
        self.assertFalse(paired_summary([20], [20])["pass"])

    def test_wrong_card_missing_endpoint_and_incomplete_observations(self):
        launch = {"action": "launch", "index": 0, "start_ns": 1, "end_ns": 2,
                  "observed": ["Billing", "Mobile"]}
        select = {"action": "select", "index": 0, "start_ns": 2, "end_ns": 3,
                  "observed": ["Billing", "sample-92"]}
        detail = {"action": "detail", "index": 0, "start_ns": 3, "end_ns": 4,
                  "observed": ["Billing", "sample-92", "0"]}
        quiet = {"action": "idle", "points": [[4, 10, 3], [1_000_000_004, 11, 3]]}
        for events in ([launch, select, detail],
                       [launch, select, detail | {"end_ns": None}, quiet],
                       [launch, select, detail | {"observed": ["Billing", "sample-97", "0"]}, quiet]):
            with self.assertRaises(ValueError):
                validate(events, "sample", 1, 1, [], (1, 1))

    def test_mass_fingerprint_changes_with_card_data(self):
        card = {"id": "CF-1", "name": "Invented", "desc": "Example", "pos": 1}
        group = {"id": "ready", "name": "Ready", "cards": [card]}
        self.assertNotEqual(mass_fingerprint([group]),
                            mass_fingerprint([group | {"cards": [card | {"desc": "Different"}]}]))

    def test_missing_late_or_wrong_status_fails(self):
        boot = {"action": "launch", "start_ns": 1, "end_ns": 2,
                "observed": ["Perf Orchard", "Perf Harbor"]}
        write = {"action": "write", "start_ns": 3, "end_ns": 4,
                 "before": ["Perf Orchard", "CF-1", MOVE["fromColumn"], MOVE["fromStatus"]],
                 "card": "CF-1", "list": MOVE["toList"]}
        status = {"action": "status", "start_ns": 4, "end_ns": 4 + UPDATE_SECONDS * 10**9,
                  "observed": ["Perf Orchard", "CF-1", MOVE["toColumn"], MOVE["toStatus"]]}
        reference = status_metrics([boot, write, status | {"end_ns": status["end_ns"] + 1}])
        accepted = status_metrics([boot, write, status])
        self.assertEqual(accepted["delay_ms"], UPDATE_SECONDS * 1000)
        self.assertTrue(status_verdict({"baseline": reference, "candidate": accepted})["pass"])
        self.assertFalse(status_verdict({"baseline": reference, "candidate": reference})["pass"])
        for events in ([boot, write], [boot, write, status | {"observed": write["before"]}]):
            with self.assertRaises(ValueError):
                status_metrics(events)

    def test_idle_checks_both_normal_metrics_and_records_sample(self):
        idle = {"cpu_pct": 1, "rss_median_bytes": 10, "rss_peak_bytes": 20}
        data = {mass: {"baseline": {"idle": idle}, "candidate": {"idle": idle | {"cpu_pct": 0.5}}}
                for mass in ("sample", "large")}
        rows = verdict(data, ("S5",))
        self.assertFalse(rows["large"]["S5"]["pass"])
        self.assertFalse(rows["sample"]["S5"]["both_metrics_decreased"])
        data["large"]["candidate"]["idle"]["rss_median_bytes"] = 9
        self.assertTrue(verdict(data, ("S5",))["large"]["S5"]["pass"])
