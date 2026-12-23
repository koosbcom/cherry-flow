#!/usr/bin/env python3
"""Run CF-515 against two sealed D1 builds and report a verdict."""
import argparse
from datetime import datetime, timezone
from fractions import Fraction
import json
from pathlib import Path
from statistics import median
import shutil
import subprocess
import sys

sys.dont_write_bytecode = True

from measure import (BASE, HERE, MASSES, compare, digest, load_build, load_scenario, mach_timebase,
                     run, trial, validate, validate_rapid, write_json)
from metrics import latency, quantile

ROUNDS, REPETITIONS, IDLE_SECONDS = 3, 6, 145
UPDATE_SECONDS = 70  # D1's visible board poll (60 s) plus one polling tick (10 s).
STATUS_OBSERVE_SECONDS = 90
LATENCIES = {"S1": ("launch/first",), "S2": ("select/first", "select/repeat"),
             "S3": ("detail/first", "detail/repeat")}
SCENARIOS = (*LATENCIES, "S4", "S5")
LIMIT = Fraction(1, 10)
SAMPLE_FIRST_SELECTION_LIMIT = Fraction("1.23")
MOVE = {"fromList": "perf-1", "toList": "perf-3", "fromColumn": "Ready",
        "toColumn": "Building", "fromStatus": "Not picked up", "toStatus": "Not tracked",
        "windowSeconds": STATUS_OBSERVE_SECONDS}


def mass_fingerprint(lists):
    fields = ("id", "name", "desc", "pos")
    rows = [[group["id"], group["name"], [[card[field] for field in fields] for card in group["cards"]]]
            for group in lists]
    return digest(json.dumps(rows).encode())


def expectations(mass, scenario_path):
    if mass == "sample":
        return {
            "sample-92": {"description": "Topic: Tax rules", "comments": [], "count": 0},
            "sample-93": {"description": "Topic: Push alerts", "comments": [], "count": 0},
            "sample-97": {"description": "Topic: Invoices", "comments": [], "count": 0},
        }, "sample-97"
    if mass == "large":
        return {
            f"CF-{i + 1}": {"description": f"Topic: Fixture {i:02d}\n\nInvented description for card {i:04d}.",
                            "comments": [f"Invented comment {i:04d}."], "count": 1}
            for i in (0, 1, 4)
        }, "CF-5"
    local = json.loads((scenario_path / "acceptance.json").read_text())
    return local["content"], local["alternateCard"]


def action_metrics(events, mass, seconds, refreshes, timebase, content, alternate, rapid, lines):
    targets = MASSES[mass]["targets"]
    first = targets[0]
    regular_count = 1 + REPETITIONS * 2 + 1
    regular, checked = [], []
    for raw in events[:regular_count + len(targets)]:
        (checked if raw["action"] == "content" else regular).append(raw)
    observed = [{"action": "content", "card": card,
                 "description": content[card]["description"], "comments": content[card]["comments"]}
                for _, card, _ in targets]
    compare(checked, observed)
    for event in regular:
        if event["action"] == "detail" and any(type(event.get(key)) is not int
                                              for key in ("description_ns", "comments_ns")):
            raise ValueError("missing description or comments marker")
    data = validate(regular, mass, REPETITIONS, seconds, refreshes, timebase)
    points = regular[-1]["points"]
    data["idle"]["points"] = points
    if len(points) < seconds or any(b[0] - a[0] > 2_000_000_000 for a, b in zip(points, points[1:])):
        raise ValueError("incomplete idle sampling")
    extras = events[regular_count + len(targets):]
    compare(len(extras), 10)
    validate_rapid(extras[:4], mass, lines if rapid else None)
    expected = [("rapid-card-press", index, [first[0], card])
                for index, card in enumerate((first[1], alternate, first[1], alternate))]
    expected.append(("rapid-card-final", 0, [first[0], alternate, str(content[alternate]["count"])]))
    compare([(event["action"], event["index"], event["observed"]) for event in extras[4:9]], expected)
    end = points[-1][0]
    for event in extras[:9]:
        if event["start_ns"] < end:
            raise ValueError("rapid actions overlap")
        latency(event["start_ns"], event["end_ns"], event["observed"], event["observed"])
        end = event["end_ns"]
    compare(extras[-1], {"action": "content", "card": alternate,
                         "description": content[alternate]["description"], "comments": content[alternate]["comments"]})
    return data


def status_metrics(events):
    compare([event["action"] for event in events], ["launch", "write", "status"])
    boot, write, seen = events
    project, card, _ = MASSES["large"]["targets"][0]
    latency(boot.get("start_ns"), boot.get("end_ns"),
            [target[0] for target in MASSES["large"]["targets"]], boot.get("observed"))
    compare(write.get("before"), [project, card, MOVE["fromColumn"], MOVE["fromStatus"]])
    compare((write.get("card"), write.get("list")), (card, MOVE["toList"]))
    latency(write.get("start_ns"), write.get("end_ns"), [card], [card])
    compare(write["start_ns"] >= boot["end_ns"], True)
    compare(write["end_ns"], seen.get("start_ns"))
    delay = latency(seen.get("start_ns"), seen.get("end_ns"),
                    [project, card, MOVE["toColumn"], MOVE["toStatus"]], seen.get("observed"))
    return {"delay_ms": delay, "write": write, "visible": seen}


def status_verdict(pair):
    if pair is None:
        return {"pass": False}
    changed = pair["candidate"]
    within = changed["visible"]["end_ns"] - changed["write"]["end_ns"] <= UPDATE_SECONDS * 1_000_000_000
    return {"pass": within, **pair}


def paired_summary(base, new):
    if not base or len(base) != len(new) or min(base + new) <= 0:
        raise ValueError("missing or incomparable series")
    def summarize(values):
        return {"samples_ms": values, "median_ms": quantile(values, .5), "p95_ms": quantile(values, .95)}

    left, right = summarize(base), summarize(new)
    ratio = median(Fraction(str(x)) for x in new) / median(Fraction(str(x)) for x in base)
    return {"baseline": left, "candidate": right, "ratio": float(ratio), "exact_ratio": str(ratio),
            "at_most_one_tenth": ratio <= LIMIT, "pass": ratio < 1}


def verdict(measurements, scenarios):
    """Apply the two-mass gate independently of the individual improvements."""
    results = {}
    for mass, sides in measurements.items():
        base, new = sides["baseline"], sides["candidate"]
        actions = {}
        for scenario, keys in LATENCIES.items():
            if scenario not in scenarios:
                continue
            series = {}
            for key in keys:
                row = paired_summary(base[key], new[key])
                per_round = 1 if key.startswith("launch") else (2 if key.endswith("first") else 4)
                ratios = [quantile(new[key][i:i + per_round], .5) / quantile(base[key][i:i + per_round], .5)
                          for i in range(0, len(base[key]), per_round)]
                row["round_ratios"] = ratios
                series[key] = row
            actions[scenario] = {"actions": series, "pass": all(item["pass"] for item in series.values())}
        eligible = [(key, row) for scenario in LATENCIES if scenario in actions
                    for key, row in actions[scenario]["actions"].items()]
        if all(scenario in scenarios for scenario in LATENCIES):
            action, winner = min(eligible, key=lambda item: Fraction(item[1]["exact_ratio"]))
            actions["one_tenth"] = {"action": action, "ratio": winner["ratio"],
                                    "pass": winner["at_most_one_tenth"]}
        if "S5" in scenarios:
            a, b = base["idle"], new["idle"]
            result = all(b[key] < a[key] for key in ("cpu_pct", "rss_median_bytes"))
            actions["S5"] = {"baseline": a, "candidate": b, "pass": result if mass != "sample" else True,
                             "both_metrics_decreased": result}
        results[mass] = actions
    return results


def apply_cf515_waiver(report):
    """Record the measured result and apply Sergio's waiver to the invented fixtures."""
    for mass in ("sample", "large"):
        rows = report["verdicts"].get(mass, {})
        if "one_tenth" in rows:
            target = rows["one_tenth"]
            target["threshold_met"] = target.get("threshold_met", target["pass"])
            target.update({"waived": True, "pass": True})
        if mass == "sample" and "S2" in rows:
            selection = rows["S2"]["actions"]
            first = selection["select/first"]
            if not first["pass"] and Fraction(first["exact_ratio"]) <= SAMPLE_FIRST_SELECTION_LIMIT:
                first["accepted_by_waiver"] = True
                rows["S2"]["pass"] = selection["select/repeat"]["pass"]


def report_exit_code(report):
    if report["invalid_trials"]:
        return 2
    required = set(report["scenarios"])
    if required.issuperset(LATENCIES):
        required.add("one_tenth")
    passed = True
    for mass in report["masses"]:
        expected = required if mass == "large" else required - {"S4"}
        observed = report["verdicts"].get(mass, {})
        if not expected.issubset(observed):
            return 2
        passed = passed and all(observed[scenario]["pass"] for scenario in expected)
    return int(not passed)


def collect(args):
    scenario_path = args.scenario
    local = load_scenario(scenario_path) if scenario_path else None
    default_scenarios = (*LATENCIES, "S5") if local else SCENARIOS
    scenarios = tuple(dict.fromkeys(args.only or default_scenarios))
    if local and "S4" in scenarios:
        raise ValueError("S4 requires the invented large fixture")
    masses = ["local"] if local else (["large"] if scenarios == ("S4",) else ["sample", "large"])
    builds = dict(zip(("baseline", "candidate"), map(load_build, (args.baseline, args.candidate))))
    left, right = (build[0] for build in builds.values())
    for key in ("configuration", "toolchain", "probe_sha256"):
        compare(left[key], right[key])
    compare(left["source_sha"], BASE)
    if "sample" in masses:
        compare(left["sample_blob"], right["sample_blob"])
    root = args.output
    root.mkdir(parents=True)
    shutil.copy2(args.baseline / "probe.patch", root / "probe.patch")
    driver = root / "drive"
    run("swiftc", "-O", HERE / "drive.swift", "-o", driver)
    timebase = mach_timebase()
    report = {"builds": [left, right], "masses": {mass: MASSES[mass] for mass in masses},
              "scenarios": scenarios, "measurements": {}, "verdicts": {}, "trials": [],
              "fixture_fingerprints": {"sample": left["sample_blob"]} if "sample" in masses else {},
              "invalid_trials": [],
              "started_utc": datetime.now(timezone.utc).isoformat(),
              "macOS": run("sw_vers"), "hardware": run("/usr/sbin/sysctl", "-n", "hw.model"),
              "cpu_timebase_ns_per_tick": timebase, "rounds": ROUNDS, "repetitions": REPETITIONS,
              "idle_seconds": IDLE_SECONDS, "update_window_seconds": UPDATE_SECONDS,
              "status_observation_seconds": STATUS_OBSERVE_SECONDS, "exit_code": 2}
    report_path = root / "report.json"
    write_json(report_path, report)

    def paired(mass, name, index, seconds, settings, validate_events, rapid=False):
        def check_mass(lists):
            fingerprint = mass_fingerprint(lists)
            compare(report["fixture_fingerprints"].setdefault(mass, fingerprint), fingerprint)

        order = list(builds)
        if index % 2:
            order.reverse()
        for attempt in (1, 2):
            pair = {}
            try:
                for label in order:
                    raw = root / f"{mass}-{name}-{label}-{attempt}.jsonl"
                    record = {"raw": raw.name, "mass": mass, "run": name, "side": label, "attempt": attempt}
                    report["trials"].append(record)
                    options = {"driver": settings, "validate": validate_events(label), "check_mass": check_mass}
                    pair[label] = trial(builds[label], mass, raw, driver, REPETITIONS, seconds, timebase,
                                        scenario=local, rapid=rapid, acceptance=options)
                    record["complete"] = True
                write_json(report_path, report)
                return pair
            except (ValueError, KeyError, subprocess.SubprocessError) as error:
                record["error"] = str(error)
                print(f"{raw.name}: {error}", file=sys.stderr)
                write_json(report_path, report)
                if attempt == 2:
                    report["invalid_trials"].append(raw.name)
                    write_json(report_path, report)
        return None

    if "S4" in scenarios:
        pair = paired("large", "external", 1, STATUS_OBSERVE_SECONDS, {"content": {}, "move": MOVE},
                      lambda _: lambda events, _lines, _reads: status_metrics(events))
        report["verdicts"]["large"] = {"S4": status_verdict(pair)}
        write_json(report_path, report)

    for mass in masses:
        if any(scenario != "S4" for scenario in scenarios):
            content, alternate = expectations(mass, scenario_path)
            settings = {"content": content, "alternateCard": alternate}
            data = {label: {} for label in builds}
            for index in range(ROUNDS + 1):
                seconds = IDLE_SECONDS if index == 1 and "S5" in scenarios else 1
                name = f"run-{index}" if index else "warmup"

                def validator(label):
                    return lambda events, lines, reads: action_metrics(
                        events, mass, seconds, reads, timebase, content, alternate, label == "candidate", lines
                    )

                pair = paired(mass, name, index, seconds, settings, validator, rapid=True)
                if pair is None:
                    break
                if not index:
                    continue
                for label, metrics in pair.items():
                    for key, value in metrics.items():
                        if key != "idle":
                            data[label].setdefault(key, []).extend(value)
                        elif seconds == IDLE_SECONDS:
                            data[label]["idle"] = value
            else:
                report["measurements"][mass] = data
                report["verdicts"].setdefault(mass, {}).update(verdict({mass: data}, scenarios)[mass])
                write_json(report_path, report)

    apply_cf515_waiver(report)
    report["exit_code"] = report_exit_code(report)
    write_json(report_path, report)
    print(report_path)
    return report["exit_code"]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for key in ("baseline", "candidate", "output"):
        parser.add_argument(f"--{key}", type=lambda value: Path(value).resolve(), required=True)
    parser.add_argument("--only", choices=SCENARIOS, action="append", help="scenario to check (repeatable)")
    parser.add_argument("--scenario", type=Path, help="read-only local fixture")
    try:
        return collect(parser.parse_args())
    except (ValueError, KeyError, OSError, subprocess.SubprocessError) as error:
        print(error, file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
