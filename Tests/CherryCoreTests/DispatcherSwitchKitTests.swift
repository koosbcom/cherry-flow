import Foundation
import Testing
@testable import CherryCore

// CF-385: scripts/dispatcher-switch.sh in a temporary HOME, with launchctl, cherry-agent and security replaced by scripts
// that log each call. The Node folder, its cards and its events are invented.

private let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
private let kitPath = repo.appendingPathComponent("scripts/dispatcher-switch.sh").path

/// Short, so the agent's socket path fits in sun_path.
private func shortFolder() throws -> URL {
    let dir = URL(fileURLWithPath: "/tmp").appendingPathComponent("cf-sw-\(UUID().uuidString.prefix(8))")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

private func write(_ text: String, _ url: URL, executable: Bool = false) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(text.utf8).write(to: url)
    if executable { try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path) }
}

private func read(_ url: URL) -> String { (try? String(contentsOf: url, encoding: .utf8)) ?? "" }

/// Every file under the folder with its bytes: equal snapshots mean equal checksums.
private func snapshot(_ dir: URL) -> [String: Data] {
    var out: [String: Data] = [:]
    let base = dir.resolvingSymlinksInPath().path
    guard let walk = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil) else { return out }
    for case let url as URL in walk {
        let path = url.resolvingSymlinksInPath().path
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: path, isDirectory: &isDir), !isDir.boolValue {
            out[String(path.dropFirst(base.count))] = FileManager.default.contents(atPath: path) ?? Data()
        }
    }
    return out
}

/// Where SwiftPM put `cherry-agent`: next to the test bundle or in `.build/debug`.
private func agentBinary() throws -> URL {
    var places: [URL] = Bundle.allBundles.map(\.bundleURL).filter { $0.pathExtension == "xctest" }.map { $0.deletingLastPathComponent() }
    places.append(URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent())
    places.append(repo.appendingPathComponent(".build/debug"))
    let found = places.map { $0.appendingPathComponent("cherry-agent") }.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    return try #require(found, "cherry-agent is not built; run swift build first")
}

private final class Output: @unchecked Sendable {
    private let lock = NSLock(); private var data = Data()
    func append(_ d: Data) { lock.lock(); data.append(d); lock.unlock() }
    var text: String { lock.lock(); defer { lock.unlock() }; return String(decoding: data, as: UTF8.self) }
}

private func run(_ exe: String, _ args: [String], env: [String: String]) throws -> (status: Int32, out: String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: exe)
    p.arguments = args
    p.environment = env
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = pipe
    try p.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return (p.terminationStatus, String(decoding: data, as: UTF8.self))
}

/// A temporary HOME, a fake bin folder and an invented Node folder.
private struct Bench {
    let home: URL, bin: URL, node: URL, calls: URL
    var support: URL { home.appendingPathComponent("Library/Application Support/Cherry Flow") }
    var label: String { "test.node" }
    var flags: [String] { ["--node-dir", node.path, "--node-label", label, "--old-agent-label", "test.old"] }

    init() throws {
        home = try shortFolder()
        bin = home.appendingPathComponent("fakebin")
        node = home.appendingPathComponent("node")
        calls = home.appendingPathComponent("calls.log")
        try write(#"{"pollSeconds":30,"lists":{"needs":"Needs Robin"}}"#, node.appendingPathComponent("config.json"))
        try write(#"{"repos":{}}"#, node.appendingPathComponent("dispatcher-overrides.json"))
        try write(#"{"cards":{"Abcd1234":{"shortLink":"Abcd1234","phase":"building"}}}"#, node.appendingPathComponent("state.json"))
        try write(#"{"t":"2026-12-10T12:00:00.000Z","act":"start groomer XQ-1"}"# + "\n", node.appendingPathComponent("events.jsonl"))
        try write("Groom the card.\n", node.appendingPathComponent("prompts/groomer.md"))
        try write("Build the card.\n", node.appendingPathComponent("prompts/builder.md"))
        try write("<plist/>\n", home.appendingPathComponent("Library/LaunchAgents/test.node.plist"))
        try write("""
        #!/bin/bash
        echo "launchctl $*" >> "$CALLS"
        case "$1" in
          bootout) touch "$CALLS.node-out" ;;
          bootstrap) rm -f "$CALLS.node-out" ;;
          print) [ ! -e "$CALLS.node-out" ] ;;
        esac
        """, bin.appendingPathComponent("launchctl"), executable: true)
        try write("""
        #!/bin/bash
        echo "cherry-agent $*" >> "$CALLS"
        case "$1" in
          shadow-compare) echo "| groom | 1 |"; echo "$FAKE_VERDICT"; [ "$FAKE_VERDICT" = PASS ] ;;
          migrate-config)
            out=""; prev=""
            for a in "$@"; do [ "$prev" = --out ] && out="$a"; prev="$a"; done
            mkdir -p "$(dirname "$out")"; printf '{\\n  "mode" : "shadow",\\n  "slots" : 3\\n}\\n' > "$out" ;;
          import-state) echo "imported 1, unknown 0" ;;
        esac
        """, bin.appendingPathComponent("cherry-agent"), executable: true)
        try write("#!/bin/bash\necho \"security $*\" >> \"$CALLS\"\n", bin.appendingPathComponent("security"), executable: true)
    }

    func kit(_ step: String, _ extra: [String] = [], verdict: String = "PASS", agent: String? = nil) throws -> (status: Int32, out: String) {
        try run("/bin/bash", [kitPath, step] + flags + extra, env: [
            "HOME": home.path, "PATH": "\(bin.path):/usr/bin:/bin", "CALLS": calls.path, "FAKE_VERDICT": verdict,
            "LAUNCHCTL": bin.appendingPathComponent("launchctl").path,
            "CHERRY_AGENT": agent ?? bin.appendingPathComponent("cherry-agent").path, "SWITCH_WAIT_SECONDS": "5",
        ])
    }

    /// The logged calls, from the given line on.
    func log(from: Int = 0) -> [String] { Array(read(calls).split(separator: "\n").map(String.init).dropFirst(from)) }
    var mode: String? {
        let text = read(support.appendingPathComponent("dispatcher.json"))
        return (try? JSONValue.parse(Data(text.utf8)))?["mode"]?.string
    }
}

@Suite(.serialized) struct DispatcherSwitchKitTests {
    @Test("switch refuses without PASS") func refusesWithoutPass() throws {
        let b = try Bench()
        defer { try? FileManager.default.removeItem(at: b.home) }
        #expect(try b.kit("install").status == 0)
        let before = snapshot(b.node), mark = b.log().count

        let (status, out) = try b.kit("switch", verdict: "NOT YET: groom, merge")
        #expect(status != 0, "printed: \(out)")
        #expect(out.contains("NOT YET"), "printed: \(out)")
        let after = b.log(from: mark)
        #expect(after.count == 1 && after[0].hasPrefix("cherry-agent shadow-compare"), "calls: \(after)")
        #expect(!b.log().contains { $0.contains("bootout") })
        #expect(b.mode == "shadow")
        #expect(snapshot(b.node) == before)

        // CAP REACHED needs Sergio's --force-cap.
        #expect(try b.kit("switch", verdict: "CAP REACHED (day 11 of 10): Sergio decides").status != 0)
        #expect(!b.log().contains { $0.contains("bootout") })
        #expect(try b.kit("switch", ["--force-cap"], verdict: "CAP REACHED (day 11 of 10): Sergio decides").status == 0)
        #expect(b.log().contains { $0.contains("bootout") })
    }

    @Test("switch then undo brings Node back") func switchThenUndo() throws {
        let b = try Bench()
        defer { try? FileManager.default.removeItem(at: b.home) }
        let before = snapshot(b.node)
        let uid = try run("/usr/bin/id", ["-u"], env: [:]).out.trimmingCharacters(in: .whitespacesAndNewlines)

        let install = try b.kit("install")
        #expect(install.status == 0, "printed: \(install.out)")
        let installCalls = b.log()
        #expect(installCalls == [
            "cherry-agent install --migrate-label test.old",
            "cherry-agent migrate-config \(b.node.path)/config.json \(b.node.path)/dispatcher-overrides.json --out \(b.support.path)/dispatcher.json --mode shadow",
        ])
        #expect(b.mode == "shadow")
        #expect(read(b.support.appendingPathComponent("prompts/groomer.md")) == "Groom the card.\n")
        #expect(read(b.support.appendingPathComponent("prompts/builder.md")) == "Build the card.\n")

        let compare = try b.kit("compare")
        #expect(compare.status == 0)
        let since = read(b.support.appendingPathComponent("dispatcher-switch-since.txt")).trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(b.log(from: 2) == ["cherry-agent shadow-compare --node \(b.node.path)/events.jsonl --swift \(b.support.path)/shadow-events.jsonl --known \(b.support.path)/known-differences.txt --since \(since)"])

        let switched = try b.kit("switch")
        #expect(switched.status == 0, "printed: \(switched.out)")
        let switchCalls = b.log(from: 3)
        #expect(switchCalls.map { $0.split(separator: " ").prefix(2).joined(separator: " ") } == [
            "cherry-agent shadow-compare", "launchctl bootout", "launchctl print", "cherry-agent import-state",
        ], "calls: \(switchCalls)")
        #expect(switchCalls[1] == "launchctl bootout gui/\(uid)/test.node")
        #expect(switchCalls[3] == "cherry-agent import-state \(b.node.path)/state.json")
        #expect(b.mode == "live")

        // Live events after the switch are what undo lists.
        try write(#"{"t":"2026-12-17T10:00:00.000Z","act":"move XQ-1 -> Ready"}"# + "\n", b.support.appendingPathComponent("events.jsonl"))
        let undo = try b.kit("undo")
        #expect(undo.status == 0, "printed: \(undo.out)")
        #expect(b.log(from: 3 + switchCalls.count) == ["launchctl bootstrap gui/\(uid) \(b.home.path)/Library/LaunchAgents/test.node.plist"])
        #expect(undo.out.contains("move XQ-1 -> Ready"), "printed: \(undo.out)")
        #expect(b.mode == "off")
        #expect(snapshot(b.node) == before)
    }

    @Test("install prints keychain commands, runs none") func keychainPrintedOnly() throws {
        let b = try Bench()
        defer { try? FileManager.default.removeItem(at: b.home) }
        let (status, out) = try b.kit("install", ["--keychain-service", "old-service"])
        #expect(status == 0, "printed: \(out)")
        #expect(out.contains(#"security add-generic-password -U -s "Cherry Flow" -a "<account>" -w"#), "printed: \(out)")
        #expect(out.contains(#"security find-generic-password -s "old-service""#), "printed: \(out)")
        #expect(!b.log().contains { $0.hasPrefix("security") })

        // The known-differences file starts empty and is never truncated afterwards.
        let known = b.support.appendingPathComponent("known-differences.txt")
        #expect(FileManager.default.fileExists(atPath: known.path) && read(known).isEmpty)
        try write("* other: noise\n", known)
        #expect(try b.kit("install").status == 0)
        #expect(read(known) == "* other: noise\n")
        #expect(!b.log().contains { $0.hasPrefix("security") })
    }

    @Test("switch --dry-run prints the steps and runs none") func dryRun() throws {
        let b = try Bench()
        defer { try? FileManager.default.removeItem(at: b.home) }
        let before = snapshot(b.node)
        for step in ["install", "compare", "switch", "undo"] {
            let (status, out) = try b.kit(step, ["--dry-run"])
            #expect(status == 0, "\(step) printed: \(out)")
            #expect(out.contains("+ "), "\(step) printed: \(out)")
        }
        #expect(b.log().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: b.support.path))
        #expect(snapshot(b.node) == before)
    }

    @Test("switch imports through the real agent") func throughRealAgent() throws {
        let b = try Bench()
        defer { try? FileManager.default.removeItem(at: b.home) }
        let agent = try agentBinary()
        let env = ["HOME": b.home.path, "PATH": "/usr/bin:/bin"]

        // Two invented cards in the agent's database (CF-1, CF-2), a shadow run that saw every transition on both sides.
        let board = b.home.appendingPathComponent("board.json"), actions = b.home.appendingPathComponent("actions.json")
        try write("""
        {"id":"b0000000000000000000beef","name":"Board",
         "lists":[{"id":"l-build","name":"Building","closed":false,"pos":1},{"id":"l-done","name":"Done","closed":false,"pos":2}],
         "labels":[],
         "cards":[
          {"id":"65000001aaaaaaaaaaaaaaaa","shortLink":"Abcd1234","name":"[Shop] Checkout","desc":"Repo: acme/shop","idList":"l-build","pos":1,"idLabels":[],"closed":false},
          {"id":"65000002bbbbbbbbbbbbbbbb","shortLink":"Bcde2345","name":"[Shop] Cart","desc":"Repo: acme/shop","idList":"l-done","pos":1,"idLabels":[],"closed":false}
         ]}
        """, board)
        try write("[]", actions)
        let seeded = try run(agent.path, ["import", "--board", board.path, "--actions", actions.path], env: env)
        try #require(seeded.status == 0, "import printed: \(seeded.out)")
        try write("""
        {"cards":{"Abcd1234":{"shortLink":"Abcd1234","phase":"building","nudges":1},"Bcde2345":{"shortLink":"Bcde2345","phase":"done"}},"lastTick":1796731200000}
        """, b.node.appendingPathComponent("state.json"))
        let events = everyTransition().joined(separator: "\n") + "\n"
        try write(events, b.node.appendingPathComponent("events.jsonl"))
        try write(events, b.support.appendingPathComponent("shadow-events.jsonl"))
        try write("", b.support.appendingPathComponent("known-differences.txt"))
        try write("2026-12-01T00:00:00Z\n", b.support.appendingPathComponent("dispatcher-switch-since.txt"))
        try write(#"{"mode":"shadow","pollSeconds":3600}"#, b.support.appendingPathComponent("dispatcher.json"))
        let before = snapshot(b.node)

        let serve = Process(), output = Output(), pipe = Pipe()
        serve.executableURL = agent
        serve.arguments = ["serve", "--dispatcher", b.home.appendingPathComponent("no-dispatcher").path]
        serve.environment = env
        serve.standardOutput = pipe
        serve.standardError = pipe
        pipe.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil } else { output.append(d) }
        }
        try serve.run()
        defer {
            pipe.fileHandleForReading.readabilityHandler = nil
            if serve.isRunning { serve.terminate() }
            serve.waitUntilExit()
        }
        let deadline = Date().addingTimeInterval(30)
        while Date() < deadline, serve.isRunning, !output.text.contains("CherryAgent on ") { usleep(20_000) }
        try #require(output.text.contains("CherryAgent on "), "agent printed: \(output.text)")
        let pid = serve.processIdentifier

        let (status, out) = try b.kit("switch", agent: agent.path)
        #expect(status == 0, "printed: \(out)")
        #expect(out.contains("PASS"), "printed: \(out)")
        #expect(out.contains("imported 2, unknown 0"), "printed: \(out)")
        #expect(b.mode == "live")
        #expect(serve.isRunning && serve.processIdentifier == pid, "agent printed: \(output.text)")
        #expect(b.log().map { $0.split(separator: " ").prefix(2).joined(separator: " ") } == ["launchctl bootout", "launchctl print"])

        serve.terminate()
        serve.waitUntilExit()
        let db = b.support.appendingPathComponent("cherry-flow.sqlite").path
        let rows = try run("/usr/bin/sqlite3", [db, "SELECT card FROM dispatcher_state ORDER BY card"], env: env)
        #expect(rows.out.split(separator: "\n").map(String.init) == ["CF-1", "CF-2"], "sqlite3 printed: \(rows.out)")
        #expect(snapshot(b.node) == before)
    }
}

/// One tick per transition, a minute apart, on invented cards: both logs the same, so the report says PASS.
private func everyTransition() -> [String] {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    let start = f.date(from: "2026-12-10T12:00:00.000Z")!
    var lines: [String] = []
    func at(_ s: Double) -> String { f.string(from: start.addingTimeInterval(s)) }
    func phase(_ s: Double, _ card: String, _ from: String, _ to: String) -> String { #"{"t":"\#(at(s))","card":"\#(card)","from":"\#(from)","to":"\#(to)"}"# }
    func act(_ s: Double, _ text: String) -> String { #"{"t":"\#(at(s))","act":"\#(text)"}"# }
    func add(_ make: (Double) -> [String]) { lines += make(Double(lines.count) * 60) }
    add { [act($0, "start groomer XQ-1"), act($0, "comment XQ-1: Ready: no open questions.")] }
    add { [phase($0, "XQ-2", "starting", "building"), act($0, "start builder XQ-2 on acme/shop")] }
    add { [phase($0, "XQ-3", "building", "ci"), act($0, "comment XQ-3: PR ready: https://github.com/acme/shop/pull/7. Waiting for required CI.")] }
    add { [phase($0, "XQ-4", "verifying", "approval"), act($0, "comment XQ-4: Verifier PASS and CI green on abc1234.")] }
    add { [phase($0, "XQ-5", "verifying", "building"), act($0, "send findings XQ-5"), act($0, "move XQ-5 -> Building")] }
    add { [phase($0, "XQ-6", "building", "deciding"), act($0, "start decider XQ-6")] }
    add { [phase($0, "XQ-7", "building", "asking"), act($0, "move XQ-7 -> Needs Sergio")] }
    add { [act($0, "MERGE https://github.com/acme/shop/pull/8 @ def5678"), act($0, "comment XQ-8: PR merged: https://github.com/acme/shop/pull/8.")] }
    add { [act($0, "continue XQ-9 on claudeAgent")] }
    add { [act($0, "comment XQ-10: Verifier: FAIL (send-back 1/2). Round 1: F1 new.")] }
    add { [act($0, "comment XQ-11: Stage approved by Sergio at acme/shop@abc1234.")] }
    return lines
}
