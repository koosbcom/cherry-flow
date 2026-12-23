#!/usr/bin/env python3
"""Compare two instrumented macOS builds using disposable boards."""
import argparse
from datetime import datetime, timezone
from contextlib import contextmanager, nullcontext
import ctypes
import hashlib
import itertools
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import signal
import subprocess as sp
import tempfile
import sys
import time

sys.dont_write_bytecode = True

from metrics import compare, idle, latency, quantile

HERE = Path(__file__).resolve().parent
BASE = "7d6508fa1cdd161b3a7c2c8ca6c3d073daba7cca"
SAMPLE = {"name": "sample-v1", "cards": 211, "projects": 3,
          "targets": [["Billing", "sample-92", "0"], ["Mobile", "sample-93", "0"]]}
LARGE = {"name": "large-v1", "cards": 1200, "projects": 2,
         "targets": [["Perf Orchard", "CF-1", "1"], ["Perf Harbor", "CF-2", "1"]]}
MASSES = {"sample": SAMPLE, "large": LARGE}


def run(*args, **kwargs):
    return sp.run(args, check=True, text=True, capture_output=True, **kwargs).stdout.strip()


def write_json(path, value):
    path.write_text(json.dumps(value, indent=2, sort_keys=True) + "\n")


def digest(data):
    return hashlib.sha256(data).hexdigest()


def seal(args):
    if re.fullmatch(r"[a-f0-9]{40}", args.source_sha) is None:
        raise ValueError("pass the full source commit SHA")
    sample_blob = run("git", "rev-parse", "--verify", args.source_sha + ":Sources/CherryFlow/SampleBoard.swift")
    args.output.mkdir(parents=True)
    app = args.output / "Board Performance.app" / "Contents"
    app.joinpath("MacOS").mkdir(parents=True)
    app.joinpath("Resources").mkdir()
    binaries = ["CherryFlow", "cherry-agent"]
    fingerprints = {}
    for binary in binaries:
        source = args.bin / binary
        data = source.read_bytes()
        marker = b"CHERRY_BOARD_PERF_HOME" if binary == "CherryFlow" else b"--board-perf"
        if marker not in data:
            raise ValueError(f"{binary} lacks the isolation probe")
        shutil.copy2(source, app / "MacOS" / binary)
        fingerprints[binary] = digest(data)
    resources = "CherryFlow_CherryFlow.bundle"
    shutil.copytree(args.bin / resources, app / "Resources" / resources)
    bundle_id = "app.cherryflow.board-perf." + digest(str(args.output).encode())[:16]
    plist = {"CFBundleIdentifier": bundle_id, "CFBundleName": "Board Performance",
             "CFBundleExecutable": "CherryFlow", "CFBundlePackageType": "APPL",
             "CFBundleDevelopmentRegion": "en", "CFBundleLocalizations": ["en", "pt-BR"]}
    app.joinpath("Info.plist").write_bytes(plistlib.dumps(plist))
    patch = args.probe_diff.read_bytes()
    if not patch.startswith(b"diff --git "):
        raise ValueError("pass the Git diff of the shared instrumentation")
    args.output.joinpath("probe.patch").write_bytes(patch)
    write_json(args.output / "build.json", {
        "source_sha": args.source_sha, "configuration": args.configuration, "binary_sha256": fingerprints,
        "probe_sha256": digest(patch), "toolchain": run("swift", "--version"), "sample_blob": sample_blob,
    })


def load_build(path):
    metadata = json.loads(path.joinpath("build.json").read_text())
    binaries = path / "Board Performance.app" / "Contents" / "MacOS"
    compare(metadata["probe_sha256"], digest(path.joinpath("probe.patch").read_bytes()))
    for binary in ("CherryFlow", "cherry-agent"):
        compare(metadata["binary_sha256"][binary], digest(binaries.joinpath(binary).read_bytes()))
    return metadata, binaries


def endpoint(socket, target, *options):
    return json.loads(run("/usr/bin/curl", "--silent", "--show-error", "--fail",
                          "--max-time", "3", "--unix-socket", socket, *options, "http://localhost" + target))


def load_scenario(folder):
    selection = json.loads((folder / "targets.json").read_text())
    if len(selection) != 2 or any(
        len(target) != 3 or any(not isinstance(value, str) or not value or "|" in value for value in target)
        or re.fullmatch(r"CF-[1-9][0-9]*", target[1]) is None or not target[2].isdigit()
        for target in selection
    ) or len({target[0] for target in selection}) != 2:
        raise ValueError("provide two distinct project, CF card ID, comment count triples")
    board = json.loads((folder / "board.json").read_text())
    actions = json.loads((folder / "actions.json").read_text())
    titles = [card["name"] for card in board["cards"] if not card.get("closed")]
    projects = {title.split("]", 1)[0] for title in titles if title.startswith("[") and "]" in title}
    MASSES["local"] = {"name": "local-copy", "cards": len(titles), "projects": len(projects),
                       "targets": selection, "fixture_sha256": digest(json.dumps([board, actions],
                                                                      sort_keys=True).encode())}
    return board, actions


def seed(agent, root, env, scenario):
    names = ["Backlog", "Ready", "To Do", "Building", "Verifying", "Needs Sergio", "Done", "Discarded"]
    lists = [{"id": f"perf-{i}", "name": name} for i, name in enumerate(names)]
    cards, comments = [], []
    for i in range(LARGE["cards"]):
        project = LARGE["targets"][i % 2][0]
        group = (i // 2) % 8
        # The first two cards each lead their project's Ready column.
        list_id = 1 if i < 2 else [0, 1, 2, 3, 4, 6, 7, 2][group]
        card_id = f"6b000000{i:016x}"
        cards.append({"id": card_id, "shortLink": f"perf{i:05d}", "idList": lists[list_id]["id"],
                      "name": f"[{project}] Fixture card {i:04d}", "pos": i + 1,
                      "desc": f"Topic: Fixture {i % 24:02d}\n\nInvented description for card {i:04d}."})
        comments.append({"type": "commentCard", "date": "2026-11-01T12:00:00Z",
                         "data": {"card": {"id": card_id}, "text": f"Invented comment {i:04d}."}})
    board, actions, database = (root / name for name in ("board.json", "actions.json", "board.sqlite"))
    source_board, source_actions = scenario or ({"lists": lists, "cards": cards}, comments)
    write_json(board, source_board | {"id": "perf-board"})
    write_json(actions, source_actions)
    run(agent, "import", "--db", database, "--board", board, "--actions", actions, env=env)
    return database


@contextmanager
def fixture(binaries, mass, scenario=None, check_mass=None):
    with tempfile.TemporaryDirectory(prefix="cfperf-", dir="/tmp") as temp:
        root = Path(temp).resolve()
        env = {"PATH": "/usr/bin:/bin", "HOME": str(root), "CFFIXED_USER_HOME": str(root),
               "CHERRY_BOARD_PERF_HOME": str(root), "CHERRY_BOARD_PERF_MODE": "sample" if mass == "sample" else "large", "TMPDIR": str(root),
               "GH_CONFIG_DIR": str(root / "gh"), "LANG": "en_US.UTF-8"}
        socket = root / "board.sock"
        dispatcher = root / "Library/Application Support/Cherry Flow/dispatcher"
        dispatcher.mkdir(parents=True)
        (root / "board-perf-fixture").touch()
        (dispatcher / "events.jsonl").touch()
        write_json(dispatcher / "state.json", {"cards": {}})
        write_json(dispatcher / "config.json", {"boardId": "perf-board", "keychain": {"service": "perf"},
                                               "store": {"kind": "cherry", "socket": str(socket)}, "repos": {}})
        if mass == "sample":
            yield env, socket
            return
        agent = binaries / "cherry-agent"
        database = seed(agent, root, env, scenario)
        with sp.Popen([agent, "serve", "--board-perf", "--db", database, "--socket", socket,
                       "--dispatcher", dispatcher], env=env, stdout=sp.DEVNULL) as process:
            try:
                for _ in range(100):
                    if process.poll() is not None:
                        raise ValueError("fixture agent exited")
                    if socket.exists() and endpoint(socket, "/health")["ok"]:
                        break
                    time.sleep(.05)
                else:
                    raise ValueError("fixture agent did not start")
                lists = endpoint(socket, "/1/boards/perf-board/lists?cards=open")
                compare(sum(len(group["cards"]) for group in lists), MASSES[mass]["cards"])
                if check_mass is not None:
                    check_mass(lists)
                yield env, socket
            finally:
                stop(process)


def stop(process, sig=signal.SIGTERM, timeout=25):
    if process.poll() is None:
        process.send_signal(sig)
        try:
            process.wait(timeout=timeout)
        except sp.TimeoutExpired:
            process.kill()
            process.wait()
            raise


def app_log(path, configuration, process, window=True):
    deadline = time.monotonic() + 45
    while time.monotonic() < deadline:
        if process.poll() is not None:
            raise ValueError(f"app or recorder exited early ({process.returncode}): {path}")
        lines = path.read_text().splitlines() if path.exists() else []
        if window and not any(line.endswith(" window") for line in lines):
            time.sleep(.01)
            continue
        for line in lines:
            parts = line.split()
            if len(parts) == 4 and parts[1] == "launch":
                compare(configuration, parts[3])
                return int(parts[2]), int(parts[0])
        time.sleep(.01)
    raise ValueError(f"missing probe launch for {path}")


@contextmanager
def recording(template, output, pid, seconds, gate):
    # xctrace posts a Darwin notification only after recording is active.
    libc = ctypes.CDLL("/usr/lib/libSystem.B.dylib")
    token, posted = ctypes.c_int(), ctypes.c_int()
    name = f"app.cherryflow.board-perf.{os.getpid()}.{pid}"
    if libc.notify_register_check(name.encode(), ctypes.byref(token)):
        raise ValueError("could not register for Instruments start notification")
    try:
        libc.notify_check(token, ctypes.byref(posted))
        write_json(output.with_suffix(".clock.json"), {"utc_ns": time.time_ns(),
                                                      "monotonic_ns": time.monotonic_ns()})
        argv = ["/usr/bin/xcrun", "xctrace", "record", "--no-prompt", "--template", template,
                "--time-limit", f"{seconds + 90}s", "--output", output.with_suffix(".trace"),
                "--notify-tracing-started", name, "--attach", str(pid)]
        with output.with_suffix(".recorder.log").open("w") as log, sp.Popen(
            argv, stdout=log, stderr=sp.STDOUT
        ) as recorder:
            try:
                deadline = time.monotonic() + 45
                while time.monotonic() < deadline:
                    if recorder.poll() is not None:
                        raise ValueError(f"Instruments exited early. See {log.name}")
                    if libc.notify_check(token, ctypes.byref(posted)):
                        raise ValueError("could not read Instruments start notification")
                    if posted.value:
                        gate.touch()
                        break
                    time.sleep(.02)
                else:
                    raise ValueError(f"Instruments failed to start. See {log.name}")
                yield
            finally:
                stop(recorder, signal.SIGINT, timeout=45)
            if recorder.returncode != 0:
                raise ValueError(f"Instruments failed to save its recording. See {log.name}")
    finally:
        libc.notify_cancel(token)


def mach_timebase():
    # mach_timebase_info returns the host's nanoseconds per Mach absolute-time tick.
    class Timebase(ctypes.Structure):
        _fields_ = [("numer", ctypes.c_uint32), ("denom", ctypes.c_uint32)]

    info = Timebase()
    if ctypes.CDLL("/usr/lib/libSystem.B.dylib").mach_timebase_info(ctypes.byref(info)):
        raise ValueError("could not read Mach timebase")
    return info.numer, info.denom


def trial(build, mass, output, driver, repetitions, seconds, cpu_timebase, template=None, scenario=None, rapid=False, check_selection_events=False, acceptance=None):
    metadata, binaries = build
    log = output.with_suffix(".log")
    check_mass = None if acceptance is None else acceptance.get("check_mass")
    with fixture(binaries, mass, scenario, check_mass) as (env, socket):
        app = binaries.parent.parent
        keys = ["HOME", "CFFIXED_USER_HOME", "CHERRY_BOARD_PERF_HOME", "CHERRY_BOARD_PERF_MODE"]
        if template:
            keys.append("CHERRY_BOARD_PERF_PROFILE")
            env["CHERRY_BOARD_PERF_PROFILE"] = "YES"
        options = list(itertools.chain.from_iterable(("--env", f"{k}={env[k]}") for k in keys))
        argv = ["/usr/bin/open", "-n", "-F", "-W", "--stdout", log, *options, app]
        config = []
        if acceptance is not None:
            argv += ["--args", "-AppleLanguages", "(en)"]
            settings = acceptance["driver"]
            if settings.get("move"):
                settings = settings | {"move": settings["move"] | {"socket": str(socket)}}
            config_file = output.with_suffix(".driver.json")
            write_json(config_file, settings)
            config = [config_file]
        print(f"Collecting {output.name}", flush=True)
        with sp.Popen(argv, stdout=sp.DEVNULL) as process:
            pid = None
            try:
                pid, _ = app_log(log, metadata["configuration"], process, window=not template)
                gate = Path(env["HOME"]) / "profile-release"
                context = recording(template, output, pid, seconds, gate) if template else nullcontext()
                with context:
                    if template:
                        app_log(log, metadata["configuration"], process)
                    targets = MASSES[mass]["targets"]
                    identities = [field for target in targets for field in target[:2]]
                    with output.open("w") as raw, output.with_suffix(".driver.log").open("w") as diagnostic:
                        command = [driver, str(pid), binaries / "CherryFlow", str(repetitions), str(seconds),
                                   "3" if template else "0", *identities, *(["--rapid"] if rapid else []), *config]
                        result = sp.run(command, stdout=raw, stderr=diagnostic if acceptance else None,
                                        check=False, timeout=seconds + (180 if acceptance else 75))
                    if result.returncode:
                        detail = output.with_suffix(".driver.log").read_text().strip()
                        raise ValueError(detail or f"driver exited with status {result.returncode}")
            finally:
                if pid is not None:
                    try:
                        os.kill(pid, signal.SIGTERM)
                    except ProcessLookupError:
                        pass
                stop(process)
    events = [json.loads(line) for line in output.read_text().splitlines()]
    lines = log.read_text().splitlines()
    if mass == "sample":
        compare([line.split()[2:] for line in lines if " mass " in line],
                [[str(SAMPLE["cards"]), str(SAMPLE["projects"])]])
    refreshes = [int(line.split()[0]) for line in lines if line.endswith(" board-read")]
    if acceptance is not None:
        return acceptance["validate"](events, lines, refreshes)
    if rapid:
        selection_ms = validate_rapid(events[-4:], mass, lines if check_selection_events else None)
        events = events[:-4]
    metrics = validate(events, mass, repetitions, seconds, refreshes, cpu_timebase)
    if rapid and check_selection_events:
        metrics["rapid_selection_events_ms"] = [selection_ms]
    return metrics


def validate_rapid(events, mass, app_log_lines=None):
    first, second = MASSES[mass]["targets"]
    expected = [("rapid-press", 0, first[:1]), ("rapid-press", 1, second[:1]),
                ("rapid-press", 2, first[:1]), ("rapid-final", 0, first[:2])]
    compare([(event["action"], event["index"], event["observed"]) for event in events], expected)
    last_end = 0
    for event in events:
        if not last_end <= event["start_ns"] <= event["end_ns"]:
            raise ValueError("rapid selection timestamps out of order")
        last_end = event["end_ns"]
    if app_log_lines is None:
        return None

    begin, end = events[0]["start_ns"], events[-1]["end_ns"]
    handled = []
    for line in app_log_lines:
        timestamp, _, message = line.partition(" project-selected|")
        if message and begin <= int(timestamp) <= end:
            handled.append((int(timestamp), message))
    compare([project for _, project in handled], [first[0], second[0], first[0]])
    return [(timestamp - begin) / 1e6 for timestamp, _ in handled]


def validate(events, mass, repetitions, seconds, refreshes, cpu_timebase):
    expected = [("launch", 0)] + [(action, index) for index in range(repetitions)
                                  for action in ("select", "detail")]
    compare([(event.get("action"), event.get("index")) for event in events], expected + [("idle", None)])
    targets = MASSES[mass]["targets"]
    result = {}
    last_end = 0
    for event in events[:-1]:
        action, index = event["action"], event["index"]
        identity = {"launch": [t[0] for t in targets], "select": targets[index % 2][:2],
                    "detail": targets[index % 2]}[action]
        phase = "repeat" if action != "launch" and index >= len(targets) else "first"
        key = f"{action}/{phase}"
        result.setdefault(key, []).append(latency(event.get("start_ns"), event.get("end_ns"),
                                                  identity, event.get("observed")))
        if action == "detail":
            for field in ("description", "comments"):
                observed_at = event.get(f"{field}_ns")
                if observed_at is not None:
                    compare(event["start_ns"] <= observed_at <= event["end_ns"], True)
                    result.setdefault(f"detail-{field}/{phase}", []).append(
                        latency(event["start_ns"], observed_at, identity, event["observed"]))
        if event["start_ns"] < last_end:
            raise ValueError("action time overlaps a previous action")
        last_end = event["end_ns"]
    points = events[-1].get("points", [])
    data = idle(points, cpu_timebase)
    if points[0][0] < last_end:
        raise ValueError("idle overlaps a measured action")
    compare(data["seconds"] >= seconds and data["seconds"] < seconds + 1, True)
    count = sum(points[0][0] <= n <= points[-1][0] for n in refreshes)
    if (mass != "sample" and seconds >= 140 and count < 2) or (mass == "sample" and count):
        raise ValueError(f"{mass}: unexpected number of board refreshes in idle window: {count}")
    result["idle"] = data | {"board_reads": count, "rss_samples": len(points)}
    return result


def measure(args):
    scenario = load_scenario(args.scenario) if args.scenario else None
    masses = args.mass or (["local"] if scenario else ["sample", "large"])
    if "local" in masses and scenario is None:
        raise ValueError("--mass local requires --scenario")
    left, right = map(load_build, (args.baseline, args.candidate))
    for field in ("configuration", "toolchain", "probe_sha256"):
        compare(left[0][field], right[0][field])
    compare(left[0]["source_sha"], BASE)
    if "sample" in masses:
        compare(left[0]["sample_blob"], right[0]["sample_blob"])
    args.output.mkdir(parents=True)
    shutil.copy2(args.baseline / "probe.patch", args.output / "probe.patch")
    driver = args.output / "drive"
    run("swiftc", "-O", HERE / "drive.swift", "-o", driver)
    hardware = {field: run("/usr/sbin/sysctl", "-n", field)
                for field in ("hw.model", "machdep.cpu.brand_string", "hw.memsize")}
    cpu_timebase = mach_timebase()
    report = {"cpu_timebase_ns_per_tick": cpu_timebase, "hardware": hardware, "macOS": run("sw_vers"), "builds": [left[0], right[0]],
              "masses": {mass: MASSES[mass] for mass in masses}, "idle_seconds": args.idle, "rounds": args.rounds,
              "started_utc": datetime.now(timezone.utc).isoformat(),
              "power_source": run("/usr/bin/pmset", "-g", "batt").splitlines()[0],
              "window_points": [1440, 900], "warmup_launches_per_build": 1,
              "actions_per_trial": 2 if args.profile else args.repetitions, "measurements": {},
              "endpoints": {"launch": "process start to AX overview and enabled project buttons",
                            "select": "AXPress to correct project/card button and absence of other projects' cards",
                            "detail": "AXPress to correct description disclosure and successful comments state",
                            "idle": "visible board, 5 s stabilization, then app process counters at ~1 Hz"},
              "units": {"latency": "ms", "cpu_pct": "% of one CPU", "rss": "bytes", "time": "monotonic ns",
                        "idle_points": ["monotonic ns", "process user + system Mach ticks", "RSS bytes"]}}
    if args.profile:
        write_json(args.output / "protocol.json", report)
        available = run("/usr/bin/xcrun", "xctrace", "list", "templates").splitlines()
        for mass, template in itertools.product(masses, ("Time Profiler", "SwiftUI")):
            if template not in available:
                if template == "SwiftUI":
                    print("SwiftUI template unavailable", flush=True)
                    continue
                raise ValueError("Time Profiler template unavailable")
            output = args.output / f"{mass}-{template}.jsonl"
            data = trial(left, mass, output, driver, 2, args.idle if mass != "sample" else 15, cpu_timebase, template, scenario)
            write_json(output.with_suffix(".json"), data)
        return
    for mass in masses:
        collected = {label: {} for label in ("baseline", "candidate")}
        for index in range(args.rounds + 1):
            order = [(left, "baseline"), (right, "candidate")]
            if index % 2:
                order.reverse()
            for build, label in order:
                kind = "warmup" if index == 0 else f"run-{index}"
                data = trial(build, mass, args.output / f"{mass}-{label}-{kind}.jsonl", driver,
                             args.repetitions, args.idle if index == 1 else 1, cpu_timebase,
                             scenario=scenario, rapid=args.rapid, check_selection_events=label == "candidate")
                if index:
                    for key, value in data.items():
                        if key != "idle" or index == 1:
                            collected[label].setdefault(key, []).extend(value if key != "idle" else [value])
        report["measurements"][mass] = {
            label: {key: ({"n": len(values), "median_ms": quantile(values, .5), "p95_ms": quantile(values, .95)}
                          if key not in ("idle", "rapid_selection_events_ms") else
                          values[0] if key == "idle" else values) for key, values in collection.items()}
            for label, collection in collected.items()
        }
        write_json(args.output / "report.json", report)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    package = commands.add_parser("seal", help="stage a SwiftPM build without installing it")
    for field in ("bin", "output", "probe-diff"):
        package.add_argument(f"--{field}", required=True, type=lambda s: Path(s).resolve())
    package.add_argument("--source-sha", required=True)
    package.add_argument("--configuration", choices=("debug", "release"), required=True)
    measure_parser = commands.add_parser("measure", help="collect raw samples and summary")
    for field in ("baseline", "candidate", "output"):
        measure_parser.add_argument(f"--{field}", required=True, type=lambda s: Path(s).resolve())
    measure_parser.add_argument("--mass", choices=("sample", "large", "local"), nargs="+")
    measure_parser.add_argument("--scenario", type=Path)
    measure_parser.add_argument("--rounds", type=int, default=3)
    measure_parser.add_argument("--repetitions", type=int, default=10)
    measure_parser.add_argument("--idle", type=int, default=145)
    measure_parser.add_argument("--profile", action="store_true")
    measure_parser.add_argument("--rapid", action="store_true", help="press A, B, A after idle and check the final cards")
    serving = commands.add_parser("fixture", help="serve an invented board until interrupted")
    serving.add_argument("--build", required=True, type=Path)
    args = parser.parse_args()
    if args.command == "seal":
        seal(args)
    elif args.command == "fixture":
        _, binaries = load_build(args.build.resolve())
        with fixture(binaries, "large") as (_, socket):
            print(socket, flush=True)
            try:
                while True:
                    signal.pause()
            except KeyboardInterrupt:
                pass
    else:
        if args.rounds < 1 or args.repetitions < 4 or args.idle < 140:
            parser.error("need positive rounds, at least four actions per trial and 140 idle seconds")
        measure(args)


if __name__ == "__main__":
    main()
