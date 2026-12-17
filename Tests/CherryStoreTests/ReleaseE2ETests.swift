import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import CherryCore
@testable import CherryStore
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

// CF-387: release 0.1 end to end. Each scenario runs the real cherry-agent, scripts/dispatcher-switch.sh, the install plan, the
// dispatcher engine and the app's own requests in a temporary HOME, data folder and socket. It stops at the OS boundary: a
// launchctl shim that keeps a fake job table, a gh that records its arguments, a T3 fake, a fixed clock, and no node.
// Businesses, repos, people, cards and PRs are invented. S5 is in Tests/CherryCoreTests/ReleaseE2ECoreTests.swift.

private let repoRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
private let switchKit = repoRoot.appendingPathComponent("scripts/dispatcher-switch.sh").path

// MARK: - Files and processes

private func write(_ text: String, _ url: URL, executable: Bool = false) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(text.utf8).write(to: url)
    if executable { try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path) }
}

private func read(_ url: URL) -> String { (try? String(contentsOf: url, encoding: .utf8)) ?? "" }

/// Where SwiftPM put `cherry-agent`: next to the test bundle or in `.build/debug`.
private func agentBinary() throws -> URL {
    var places: [URL] = Bundle.allBundles.map(\.bundleURL).filter { $0.pathExtension == "xctest" }.map { $0.deletingLastPathComponent() }
    places.append(URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent())
    places.append(repoRoot.appendingPathComponent(".build/debug"))
    let found = places.map { $0.appendingPathComponent("cherry-agent") }.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    return try #require(found, "cherry-agent is not built; run swift build first")
}

private func run(_ exe: String, _ args: [String], env: [String: String], in dir: URL? = nil) throws -> (status: Int32, out: String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: exe)
    p.arguments = args
    p.environment = env
    if let dir { p.currentDirectoryURL = dir }
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = pipe
    try p.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return (p.terminationStatus, String(decoding: data, as: UTF8.self))
}

private final class Output: @unchecked Sendable {
    private let lock = NSLock(); private var data = Data()
    func append(_ d: Data) { lock.lock(); data.append(d); lock.unlock() }
    var text: String { lock.lock(); defer { lock.unlock() }; return String(decoding: data, as: UTF8.self) }
}

/// `cherry-agent serve` on the data folder's default socket, as launchd would run it after kickstart.
private final class ServingAgent {
    let process = Process(), output = Output()
    private let pipe = Pipe()
    init(env: [String: String]) throws {
        process.executableURL = try agentBinary()
        process.arguments = ["serve"]
        process.environment = env
        process.standardOutput = pipe
        process.standardError = pipe
        let output = output
        pipe.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil } else { output.append(d) }
        }
        try process.run()
        let deadline = Date().addingTimeInterval(30)
        while Date() < deadline, process.isRunning, !output.text.contains("CherryAgent on ") { usleep(20_000) }
        try #require(output.text.contains("CherryAgent on "), "agent printed: \(output.text)")
    }
    func stop() {
        pipe.fileHandleForReading.readabilityHandler = nil
        if process.isRunning { process.terminate() }
        process.waitUntilExit()
    }
}

// MARK: - The fakes at the OS boundary

/// A clock the test moves. Starts on the whole minute.
private final class E2EClock: CherryCore.Clock, @unchecked Sendable {
    private let lock = NSLock(); private var t: Date
    init(_ start: Date) { t = start }
    var now: Date { lock.withLock { t } }
    func advance(_ minutes: Double) { lock.withLock { t = t.addingTimeInterval(minutes * 60) } }
}

/// T3 for the engine: threads answer what the test scripts, and every call is recorded with its arguments.
private final class E2ET3: T3Threads, @unchecked Sendable {
    private let lock = NSLock()
    private var statuses: [String: T3Status] = [:], replies: [String: String] = [:], picks: [String: T3Pick] = [:]
    private var titles: [String: String] = [:], limitList: [T3Limit] = [], log: [String] = [], started = 0
    var calls: [String] { lock.withLock { log } }
    private func record(_ s: String) { lock.withLock { log.append(s) } }

    func set(_ thread: String, status: T3Status, reply: String? = nil, pick: T3Pick? = nil) {
        lock.withLock {
            statuses[thread] = status
            if let reply { replies[thread] = reply }
            if let pick { picks[thread] = pick }
        }
    }
    func reply(_ thread: String, _ text: String, at: Date) { set(thread, status: .finished(at: at), reply: text) }
    func outOfUsage(_ thread: String, until: Date) {
        lock.withLock {
            statuses[thread] = .failed("You've hit your usage limit")
            limitList.removeAll { $0.thread == thread }
            limitList.append(T3Limit(thread: thread, resetAt: until))
        }
    }
    func clearLimit(_ thread: String) { lock.withLock { limitList.removeAll { $0.thread == thread } } }
    /// Threads still working, with the title they were started with.
    var working: [(thread: String, title: String)] {
        lock.withLock { titles.filter { if case .working = statuses[$0.key] { true } else { false } }.map { ($0.key, $0.value) }.sorted { $0.0 < $1.0 } }
    }

    func start(_ s: T3Start) async throws -> String {
        let id: String = lock.withLock { started += 1; let id = "T\(started)"; statuses[id] = .working; picks[id] = s.pick; titles[id] = s.title; return id }
        record("start \(s.title) on \(s.project) with \(s.pick.provider) -> \(id)")
        return id
    }
    func send(_ thread: String, _ prompt: String) async throws { record("send \(thread)"); lock.withLock { statuses[thread] = .working } }
    func status(_ thread: String) async throws -> T3Status { record("status \(thread)"); return lock.withLock { statuses[thread] ?? .working } }
    func read(_ thread: String) async throws -> String { record("read \(thread)"); return lock.withLock { replies[thread] ?? "" } }
    func pending(_ thread: String) async throws -> [T3Pending] { record("pending \(thread)"); return [] }
    func answer(_ thread: String, request: String, text: String) async throws { record("answer \(thread)") }
    func stop(_ thread: String) async throws { record("stop \(thread)") }
    func stop(_ thread: String, reason: String) async throws { record("stop \(thread)") }
    func status(thread: String) async throws -> T3ThreadStatus {
        record("status \(thread) detail")
        switch lock.withLock({ statuses[thread] ?? .working }) {
        case .working: return T3ThreadStatus(state: "running")
        case .waiting: return T3ThreadStatus(state: "waiting")
        case .failed, .limit: return T3ThreadStatus(state: "error")
        case .finished: return T3ThreadStatus(state: "idle")
        }
    }
    func settle(_ thread: String) async throws { record("settle \(thread)") }
    func limits() async throws -> [T3Limit] { record("limits"); return lock.withLock { limitList } }
    func switchModel(_ thread: String, to pick: T3Pick) async throws { record("switch \(thread) \(pick.provider)"); lock.withLock { picks[thread] = pick } }
    func models(_ thread: String) async throws -> T3Pick {
        record("models \(thread)")
        return lock.withLock { picks[thread] } ?? T3Pick(provider: "claudeAgent", model: "opus-x")
    }
    func projects() async throws -> [T3Project] { record("projects"); return [T3Project(id: "p1", title: "pilot", path: "/tmp/pilot")] }
    func availableModels() async throws -> [String: [String]] { record("availableModels"); return [:] }
    func selfTest() async -> T3Health { record("selfTest"); return .ok("0.1.7") }
}

/// The real ProcessRunner, with `/bin/launchctl` sent to the shim: the install code is the agent's, only launchd is fake.
private struct ShimRunner: CommandRunner {
    let launchctl: String
    func run(_ args: [String], in dir: URL) -> CommandResult {
        if args.first == "/bin/launchctl" { return ProcessRunner().run([launchctl] + Array(args.dropFirst()), in: dir) }
        return ProcessRunner().run(args, in: dir)
    }
}

private struct FakePR {
    var url: String, head: String, base: String
}

/// A temporary Mac: HOME, the agent's data folder, a fake bin folder (launchctl, gh, a cherry-agent wrapper) and their logs.
private struct Bench {
    let home: URL, bin: URL, jobs: URL, calls: URL, ghLog: URL, prs: URL
    let uid = Int(getuid())
    var support: URL { cherryDataFolder(home: home) }
    var node: URL { home.appendingPathComponent("node-dispatcher") }
    var launchAgents: URL { home.appendingPathComponent("Library/LaunchAgents") }
    var launchctl: String { bin.appendingPathComponent("launchctl").path }
    var wrapper: String { bin.appendingPathComponent("cherry-agent").path }
    var gh: String { bin.appendingPathComponent("gh").path }
    /// What every process here sees: no node, no ~/OpenBot, the fake bin folder first.
    var env: [String: String] { ["HOME": home.path, "PATH": "\(bin.path):/usr/bin:/bin", "LANG": "en_US.UTF-8"] }
    var flags: [String] { ["--node-dir", node.path, "--node-label", "test.node", "--old-agent-label", "test.old"] }

    init() throws {
        // Short, so the socket path fits in sun_path.
        home = URL(fileURLWithPath: "/tmp").appendingPathComponent("cf-e2e-\(UUID().uuidString.prefix(8))")
        bin = home.appendingPathComponent("fakebin")
        jobs = home.appendingPathComponent("launchd-jobs")
        calls = home.appendingPathComponent("calls.log")
        ghLog = home.appendingPathComponent("gh.log")
        prs = home.appendingPathComponent("fake-prs")
        try FileManager.default.createDirectory(at: jobs, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: prs, withIntermediateDirectories: true)
        let agent = try agentBinary().path
        // launchd: one empty file per loaded label. print answers 113 for a label that is not loaded, as launchctl does.
        try write("""
        #!/bin/bash
        echo "launchctl $*" >> "\(calls.path)"
        JOBS="\(jobs.path)"
        case "$1" in
          print) l="${2##*/}"; if [ -e "$JOBS/$l" ]; then echo "state = running"; exit 0; fi
                 echo "Could not find service \\"$l\\" in domain for user" >&2; exit 113 ;;
          bootout) rm -f "$JOBS/${2##*/}"; exit 0 ;;
          bootstrap) [ -f "$3" ] || { echo "Bootstrap failed: 5: Input/output error" >&2; exit 5; }
                     touch "$JOBS/$(basename "$3" .plist)"; exit 0 ;;
          kickstart) [ -e "$JOBS/${3##*/}" ] || exit 113; exit 0 ;;
        esac
        exit 0
        """, bin.appendingPathComponent("launchctl"), executable: true)
        // cherry-agent as the kit calls it: logged, then the real binary. `install` stops at the log: its launchd part runs in
        // the test on the shim, since the binary calls /bin/launchctl by its full path.
        try write("""
        #!/bin/bash
        echo "cherry-agent $*" >> "\(calls.path)"
        [ "$1" = install ] && exit 0
        exec "\(agent)" "$@"
        """, bin.appendingPathComponent("cherry-agent"), executable: true)
        // gh: every call recorded. A PR is a file named after its number holding "head base"; a merge marks it merged.
        try write("""
        #!/bin/bash
        printf '%s\\n' "$*" >> "\(ghLog.path)"
        PRS="\(prs.path)"
        num() { echo "${1##*/}"; }
        case "$1 $2" in
          "pr merge") touch "$PRS/$(num "$3").merged"; exit 0 ;;
          "pr checks") echo '[{"name":"ci","bucket":"pass","link":""}]'; exit 0 ;;
          "pr view")
            n="$(num "$3")"; read -r head base < "$PRS/$n" || exit 1
            st=OPEN; [ -e "$PRS/$n.merged" ] && st=MERGED
            case "$*" in
              *reviews,headRefOid*) echo "{\\"reviews\\":[],\\"headRefOid\\":\\"$head\\",\\"state\\":\\"$st\\",\\"mergeable\\":\\"MERGEABLE\\"}" ;;
              *) echo "{\\"number\\":$n,\\"state\\":\\"$st\\",\\"headRefOid\\":\\"$head\\",\\"additions\\":10,\\"deletions\\":2,\\"files\\":[{\\"path\\":\\"src/x.ts\\",\\"additions\\":10,\\"deletions\\":2}],\\"changedFiles\\":1,\\"mergedAt\\":null,\\"isDraft\\":false,\\"baseRefName\\":\\"$base\\",\\"mergeCommit\\":null}" ;;
            esac
            exit 0 ;;
          "auth status") exit 1 ;;
        esac
        case "$1" in api) echo '[]'; exit 0 ;; esac
        exit 0
        """, bin.appendingPathComponent("gh"), executable: true)
    }

    func pr(_ p: FakePR) throws { try write("\(p.head) \(p.base)\n", prs.appendingPathComponent(String(p.url.split(separator: "/").last!))) }

    /// The launchd jobs loaded now.
    var loaded: Set<String> { Set((try? FileManager.default.contentsOfDirectory(atPath: jobs.path)) ?? []) }
    func log(from: Int = 0) -> [String] { Array(read(calls).split(separator: "\n").map(String.init).dropFirst(from)) }
    var ghCalls: [String] { read(ghLog).split(separator: "\n").map(String.init) }
    var mode: String? { (try? JSONValue.parse(Data(read(support.appendingPathComponent("dispatcher.json")).utf8)))?["mode"]?.string }

    func kit(_ step: String, _ extra: [String] = []) throws -> (status: Int32, out: String) {
        var e = env
        e["LAUNCHCTL"] = launchctl; e["CHERRY_AGENT"] = wrapper; e["SWITCH_WAIT_SECONDS"] = "5"
        return try run("/bin/bash", [switchKit, step] + flags + extra, env: e)
    }

    func agent(_ args: [String]) throws -> (status: Int32, out: String) { try run(try agentBinary().path, args, env: env) }

    /// What `cherry-agent install [--migrate-label OLD]` does, in its own order, with launchctl on the shim.
    func install(migrate old: String?) throws -> InstallResult {
        let runner = ShimRunner(launchctl: launchctl)
        let migrating = try old.map { MigratingAgent(label: $0, pid: try installedAgent(label: $0, uid: uid, home: home, runner: runner)?.pid) }
        let running = try installedAgent(label: agentLabel, uid: uid, home: home, runner: runner)
        let steps = installPlan(uid: uid, home: home, appAgent: try agentBinary().path, running: running, migrating: migrating)
        return runInstall(steps, runner: runner, sleep: { _ in })
    }

    /// The engine `cherry-agent serve` runs, on the agent's own database, with T3 and the clock faked and the real gh port.
    func loop(store: Store, t3: E2ET3, clock: E2EClock) -> DispatcherLoop {
        DispatcherLoop(configURL: support.appendingPathComponent("dispatcher.json"), dataFolder: support, board: DispatcherBoardStore(store: store),
                       state: MirroredState(SQLiteStateStore(store: store), mirror: support.appendingPathComponent("state.json")),
                       t3: { t3 }, runner: ProcessRunner(environment: env), tools: DispatcherTools(gh: gh, aws: nil, security: nil), clock: clock)
    }

    func close() { try? FileManager.default.removeItem(at: home) }
}

/// A board export with every list, and the cards given as (title, list, desc). Ids carry `made` as their creation time.
private func boardExport(_ cards: [(title: String, list: String, desc: String)], made: Date, extraLists: [String] = []) -> String {
    let names = ["To Do", "Ready", "Building", "Verifying", "Needs you", "Done", "Backlog", "Discarded"] + extraLists
    let lists = names.enumerated().map { #"{"id":"l\#($0.offset)","name":"\#($0.element)","closed":false,"pos":\#($0.offset + 1)}"# }.joined(separator: ",")
    let index = Dictionary(uniqueKeysWithValues: names.enumerated().map { ($0.element, "l\($0.offset)") })
    let base = Int(made.timeIntervalSince1970)
    let rows = cards.enumerated().map { i, c in
        let desc = String(decoding: try! JSONEncoder().encode(c.desc), as: UTF8.self), title = String(decoding: try! JSONEncoder().encode(c.title), as: UTF8.self)
        let id = String(format: "%08x", base + i) + String(format: "%016x", i + 1)
        return #"{"id":"\#(id)","shortLink":"E2e\#(String(format: "%05d", i + 1))","name":\#(title),"desc":\#(desc),"idList":"\#(index[c.list]!)","pos":\#(i + 1),"idLabels":[],"closed":false}"#
    }.joined(separator: ",")
    return #"{"id":"b0000000000000000000e2e0","name":"Board","lists":[\#(lists)],"labels":[],"cards":[\#(rows)]}"#
}

/// The Node dispatcher's config.json: Alpha's pilot repo merges by itself and has a decider, Beta's loop repo converges its
/// reviews and has none, and a builder that runs out of usage goes on with antigravity.
private func nodeConfig() throws -> String {
    func json(_ r: DispatcherRepoConfig) throws -> String { String(decoding: try JSONEncoder().encode(r), as: UTF8.self) }
    let claude = DispatcherPick(provider: "claudeAgent", model: "opus-x"), codex = DispatcherPick(provider: "codex", model: "gpt-x")
    let pilot = DispatcherRepoConfig(t3Project: "pilot", baseBranch: "main", level: .a, autoMerge: true, localPath: "/tmp/pilot",
                                     builder: claude, verifier: codex, decider: DispatcherPick(provider: "claudeAgent", model: "opus-x", authority: "technical"), business: "Alpha")
    var loop = DispatcherRepoConfig(t3Project: "loop", baseBranch: "main", level: .c, localPath: "/tmp/loop", builder: claude, verifier: codex, business: "Beta")
    loop.converge = true
    return """
    {"pollSeconds":30,"lists":{"needs":"Needs Pat"},"wip":{"Alpha":8,"Beta":3},"maxSendBacks":2,"maxDecisions":3,"groomPerTick":2,
     "fallback":{"waitMinutes":15,"builder":[{"provider":"antigravity","model":"ag-x"}],"verifier":[{"provider":"antigravity","model":"ag-x"}]},
     "repos":{"acme/pilot":\(try json(pilot)),"acme/loop":\(try json(loop))}}
    """
}

/// An invented Node dispatcher folder: config, state, prompts, and its launchd plist.
private func nodeFolder(_ b: Bench, state: String = #"{"cards":{}}"#, events: String = "") throws {
    try write(try nodeConfig(), b.node.appendingPathComponent("config.json"))
    try write(state, b.node.appendingPathComponent("state.json"))
    try write(events, b.node.appendingPathComponent("events.jsonl"))
    try write("Build the card.\n", b.node.appendingPathComponent("prompts/builder.md"))
    try write("<plist/>\n", b.launchAgents.appendingPathComponent("test.node.plist"))
}

private let pilotDesc = "Type: build\nRepo: acme/pilot · Path: src\n## Goal\nx"
private let loopDesc = "Type: build\nRepo: acme/loop · Path: src\n## Goal\nx"

/// Runs the engine until `done` or `ticks` run out, a minute apart. Builders answer with their PR, verifiers with PASS.
private func drive(_ loop: DispatcherLoop, t3: E2ET3, clock: E2EClock, pr: String, ticks: Int = 30, done: () async throws -> Bool) async throws {
    for _ in 0..<ticks {
        await loop.tick()
        if try await done() { return }
        clock.advance(1)
        for (thread, title) in t3.working {
            if title.hasSuffix(" build") { t3.reply(thread, "done\nRESULT: PR \(pr)", at: clock.now) }
            if title.hasSuffix(" verify") { t3.reply(thread, "all good\nVERDICT: PASS", at: clock.now) }
        }
    }
}

@Suite(.serialized) struct ReleaseE2ETests {
    // MARK: S1

    @Test("S1 shadow compare reaches PASS or CAP REACHED") func s1ShadowCompare() async throws {
        let b = try Bench()
        defer { b.close() }
        try nodeFolder(b)
        // The old agent is loaded under its own label, with its plist.
        try write("<plist/>\n", b.launchAgents.appendingPathComponent("test.old.plist"))
        FileManager.default.createFile(atPath: b.jobs.appendingPathComponent("test.old").path, contents: nil)

        // Install: the kit asks for the agent over the old one and migrates Node's config in shadow.
        let install = try b.kit("install")
        #expect(install.status == 0, "printed: \(install.out)")
        #expect(b.log() == [
            "cherry-agent install --migrate-label test.old",
            "cherry-agent migrate-config \(b.node.path)/config.json --out \(b.support.path)/dispatcher.json --mode shadow",
        ])
        #expect(try b.install(migrate: "test.old") == .done)
        let plist = b.launchAgents.appendingPathComponent("\(agentLabel).plist").path
        #expect(b.log(from: 2) == [
            "launchctl print gui/\(b.uid)/test.old", "launchctl print gui/\(b.uid)/\(agentLabel)",
            "launchctl bootout gui/\(b.uid)/test.old", "launchctl print gui/\(b.uid)/test.old",
            "launchctl bootstrap gui/\(b.uid) \(plist)", "launchctl kickstart -k gui/\(b.uid)/\(agentLabel)",
        ])
        #expect(b.loaded == [agentLabel])
        #expect(FileManager.default.fileExists(atPath: b.launchAgents.appendingPathComponent("test.old.plist.migrated").path))
        #expect(read(URL(fileURLWithPath: plist)).contains("<string>\(installedAgentPath(home: b.home))</string>"))
        #expect(try run(installedAgentPath(home: b.home), ["--version"], env: b.env).out.trimmingCharacters(in: .whitespacesAndNewlines) == appVersion)
        #expect(b.mode == "shadow")
        let config = try #require(try readDispatcherConfig(at: b.support.appendingPathComponent("dispatcher.json")))
        #expect(config.owner == "Pat" && config.repos.keys.sorted() == ["acme/loop", "acme/pilot"] && config.businesses["Alpha"]?.autoMerge == ["acme/pilot"])
        #expect(read(b.support.appendingPathComponent("prompts/builder.md")) == "Build the card.\n")

        // A seeded store: Node is mid-flight on ten cards. The shadow knows what Node knows (its state) and reads the real board.
        let start = Date(timeIntervalSince1970: (Date().timeIntervalSince1970 / 60).rounded(.up) * 60 + 60)
        let clock = E2EClock(start)
        let cards: [(title: String, list: String, desc: String)] = [
            ("[Alpha] Groom the search box", "To Do", pilotDesc + "\n## Open questions\n- [NEEDS CLARIFICATION: page size — default: 20 — owner: Pat]"),
            ("[Alpha] Start the export", "Ready", pilotDesc),
            ("[Alpha] Fix the header", "Building", pilotDesc),
            ("[Alpha] Ship the footer", "Verifying", pilotDesc),
            ("[Alpha] Tidy the menu", "Verifying", pilotDesc),
            ("[Beta] Loop the list", "Verifying", loopDesc),
            ("[Alpha] Ask about the lock", "Building", pilotDesc),
            ("[Beta] Ask about the flag", "Building", loopDesc),
            ("[Alpha] Out of usage", "Building", pilotDesc),
            ("[Alpha] Try it locally", "Needs you", pilotDesc + "\nStage: local\nTopic: Search"),
        ]
        let storeClock = clock
        let store = try Store(path: b.support.appendingPathComponent("cherry-flow.sqlite").path, now: { storeClock.now })
        _ = try store.importBoard(Data(boardExport(cards, made: start.addingTimeInterval(-3 * 3600)).utf8), actions: Data("[]".utf8))
        let head = "5ad0e5f1a2b3c4d5"
        func url(_ n: Int, _ repo: String = "acme/pilot") -> String { "https://github.com/\(repo)/pull/\(n)" }
        for n in [3, 4, 5] { try b.pr(FakePR(url: url(n), head: head, base: "main")) }
        try b.pr(FakePR(url: url(6, "acme/loop"), head: head, base: "main"))
        let earlier = start.addingTimeInterval(-60 * 60), asked = start.addingTimeInterval(-20 * 60)
        func record(_ id: String, _ repo: String, _ business: String, _ phase: DispatcherPhase, _ edit: (inout DispatcherCardRecord) -> Void = { _ in }) -> DispatcherCardRecord {
            var r = DispatcherCardRecord(shortLink: id, business: business, repo: repo, startedAt: earlier)
            r.phase = phase; r.phaseAt = start.addingTimeInterval(-10 * 60); r.authors = ["claudeAgent"]
            edit(&r)
            return r
        }
        var seeded = DispatcherState()
        seeded.cards["CF-3"] = record("CF-3", "acme/pilot", "Alpha", .building) { $0.builder = "T-3" }
        seeded.cards["CF-4"] = record("CF-4", "acme/pilot", "Alpha", .verifying) { $0.builder = "T-4"; $0.verifier = "T-4v"; $0.pr = url(4); $0.head = head; $0.verifiedHead = head; $0.authors = ["claudeAgent", "codex"] }
        seeded.cards["CF-5"] = record("CF-5", "acme/pilot", "Alpha", .verifying) { $0.builder = "T-5"; $0.verifier = "T-5v"; $0.pr = url(5); $0.head = head; $0.verifiedHead = head }
        seeded.cards["CF-6"] = record("CF-6", "acme/loop", "Beta", .verifying) { $0.builder = "T-6"; $0.verifier = "T-6v"; $0.pr = url(6, "acme/loop"); $0.head = head; $0.verifiedHead = head; $0.reviews = 0 }
        seeded.cards["CF-7"] = record("CF-7", "acme/pilot", "Alpha", .building) { $0.builder = "T-7" }
        seeded.cards["CF-8"] = record("CF-8", "acme/loop", "Beta", .building) { $0.builder = "T-8" }
        seeded.cards["CF-9"] = record("CF-9", "acme/pilot", "Alpha", .building) { $0.builder = "T-9" }
        seeded.cards["CF-10"] = record("CF-10", "acme/pilot", "Alpha", .asking) { $0.stage = "local"; $0.resume = DispatcherResume(to: .stage); $0.askAt = asked }
        try DispatcherFileState(url: b.support.appendingPathComponent("shadow-state.json")).save(try DispatcherState.encoder().encode(seeded))
        try store.comment("CF-10", "approve", by: .user, at: start.addingTimeInterval(-5 * 60))

        let t3 = E2ET3(), at = start.addingTimeInterval(-2 * 60)
        t3.reply("T-3", "done\nRESULT: PR \(url(3))", at: at)
        t3.reply("T-4v", "all good\nVERDICT: PASS", at: at)
        t3.reply("T-5v", "VERDICT: FAIL\n1. src/menu.ts:3 the menu closes on hover", at: at)
        t3.reply("T-6v", "VERDICT: FAIL\n1. src/list.ts:9 the list drops its last row", at: at)
        t3.reply("T-7", "RESULT: QUESTION: keep the lock or drop it?", at: at)
        t3.reply("T-8", "RESULT: QUESTION: which flag turns the list on?", at: at)
        t3.set("T-9", status: .working, pick: T3Pick(provider: "claudeAgent", model: "opus-x"))
        t3.outOfUsage("T-9", until: start.addingTimeInterval(120 * 60))

        // A day of ticks, 30 minutes apart. Node switched T-9 to antigravity after the first one, as the shadow would have.
        let before = try store.changes(since: .distantPast).count
        let loop = b.loop(store: store, t3: t3, clock: clock)
        for i in 0..<48 {
            await loop.tick()
            if i == 0 { t3.set("T-9", status: .failed("You've hit your usage limit"), pick: T3Pick(provider: "antigravity", model: "ag-x")) }
            if i == 1 { t3.set("T-9", status: .working); t3.clearLimit("T-9") }
            clock.advance(30)
        }
        #expect(loop.mode == .shadow)
        #expect(try store.changes(since: .distantPast).count == before, "the shadow wrote to the cards database")
        let writes = t3.calls.filter { ["start", "send", "answer", "stop", "settle", "switch"].contains(String($0.split(separator: " ").first ?? "")) }
        #expect(writes.isEmpty, "the shadow wrote to T3: \(writes)")
        #expect(!b.ghCalls.contains { $0.hasPrefix("pr merge") }, "gh: \(b.ghCalls)")
        let shadow = read(b.support.appendingPathComponent("shadow-events.jsonl"))
        for act in ["start groomer CF-1", "start builder CF-2 on acme/pilot", "comment CF-3: PR ready: \(url(3))", "MERGE \(url(4)) @ 5ad0e5f",
                    "send findings CF-5", "comment CF-6: Verifier: FAIL (send-back 1/", "start decider CF-7", "move CF-8 -> Needs you",
                    "continue CF-9 on antigravity", "comment CF-10: Stage approved by Pat"] {
            #expect(shadow.contains(#""act":"\#(act)"#), "shadow-events.jsonl has no \(act): \(shadow)")
        }

        // Node's events.jsonl: what Node did on the same ticks, so every transition pairs.
        let nodeEvents = shadow.replacingOccurrences(of: #","dry":true"#, with: "")
        try write(nodeEvents, b.node.appendingPathComponent("events.jsonl"))
        let compare = try b.kit("compare")
        #expect(compare.status == 0, "printed: \(compare.out)")
        let since = read(b.support.appendingPathComponent("dispatcher-switch-since.txt")).trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(b.log().last == "cherry-agent shadow-compare --node \(b.node.path)/events.jsonl --swift \(b.support.path)/shadow-events.jsonl --known \(b.support.path)/known-differences.txt --since \(since)")
        let rows = compare.out.split(separator: "\n").map(String.init)
        for t in ShadowTransition.counted {
            let row = try #require(rows.first { $0.hasPrefix(t.rawValue + " ") }, "no row for \(t.rawValue): \(compare.out)")
            let hits = Int(row.dropFirst(t.rawValue.count).split(separator: " ").first ?? "") ?? 0
            #expect(hits > 0, "\(t.rawValue) has no hit: \(row)")
        }
        #expect(ShadowTransition.counted.count == 11)
        #expect(rows.last == "PASS", "printed: \(compare.out)")

        // Eleven days in, with Node never approving the stage: one transition has no hit and the cap is reached.
        let missing = nodeEvents.split(separator: "\n").filter { !$0.contains("Stage approved by") }.joined(separator: "\n") + "\n"
        try write(missing, b.node.appendingPathComponent("events.jsonl"))
        let iso = ISO8601DateFormatter()
        let capped = try b.agent(["shadow-compare", "--node", b.node.appendingPathComponent("events.jsonl").path,
                                  "--swift", b.support.appendingPathComponent("shadow-events.jsonl").path,
                                  "--since", iso.string(from: Date().addingTimeInterval(-(10 * 86_400 + 3_600)))])
        #expect(capped.status == 1, "printed: \(capped.out)")
        let stageRow = capped.out.split(separator: "\n").first { $0.hasPrefix("stage approval ") }.map(String.init) ?? ""
        #expect(stageRow.split(separator: " ").dropFirst(2).first == "0", "row: \(stageRow)")
        #expect(capped.out.split(separator: "\n").last == "CAP REACHED (day 11 of 10): Sergio decides", "printed: \(capped.out)")
    }
}

/// One tick per transition, a minute apart from `start`, on invented cards: the same on both sides, so the report says PASS.
private func elevenTransitions(from start: Date) -> String {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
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
    return lines.joined(separator: "\n") + "\n"
}

/// The board as the app reads it: through the agent's socket, by the app's own reader.
private func appBoard(_ gate: AgentWriteGate) throws -> [TrelloList] {
    let route = try #require(agentRoute(CherryApp.reader(config: nil).board()))
    guard case .answered(200, let data) = gate.send(route) else { Issue.record("the board read failed"); return [] }
    return try decodeLists(data)
}

extension ReleaseE2ETests {
    // MARK: S2

    @Test("S2 switch moves a card to merged and undo brings Node back") func s2SwitchAndUndo() async throws {
        let b = try Bench()
        defer { b.close() }
        let shadowStart = Date().addingTimeInterval(120)
        // Node's state.json: one card it finished, a record with every field Node writes.
        var finished = DispatcherCardRecord(shortLink: "E2e00002", business: "Alpha", repo: "acme/pilot", startedAt: Date().addingTimeInterval(-5_400))
        finished.phase = .done; finished.phaseAt = Date().addingTimeInterval(-1_800)
        var nodeState = DispatcherState()
        nodeState.cards["E2e00002"] = finished
        try nodeFolder(b, state: String(decoding: try DispatcherState.encoder().encode(nodeState), as: UTF8.self), events: elevenTransitions(from: shadowStart))
        FileManager.default.createFile(atPath: b.jobs.appendingPathComponent("test.node").path, contents: nil) // Node runs

        #expect(try b.kit("install").status == 0)
        #expect(try b.install(migrate: "test.old") == .done)
        #expect(b.loaded == ["test.node", agentLabel])
        let board = b.home.appendingPathComponent("board.json"), actions = b.home.appendingPathComponent("actions.json")
        try write(boardExport([("[Alpha] Add the export", "To Do", pilotDesc), ("[Alpha] Old work", "Done", pilotDesc)], made: Date().addingTimeInterval(-3_600)), board)
        try write("[]", actions)
        let imported = try b.agent(["import", "--board", board.path, "--actions", actions.path])
        try #require(imported.status == 0, "import printed: \(imported.out)")
        try write(elevenTransitions(from: shadowStart), b.support.appendingPathComponent("shadow-events.jsonl"))

        let agent = try ServingAgent(env: b.env)
        defer { agent.stop() }
        let pid = agent.process.processIdentifier
        let node = "gui/\(b.uid)/test.node"

        // Switch: PASS, Node booted out, its state imported through the live agent's socket, mode live.
        var mark = b.log().count
        let first = try b.kit("switch")
        #expect(first.status == 0, "printed: \(first.out)")
        #expect(first.out.contains("imported 1, unknown 0"), "printed: \(first.out)")
        #expect(b.log(from: mark).map { $0.split(separator: " ").prefix(2).joined(separator: " ") } == [
            "cherry-agent shadow-compare", "launchctl bootout", "launchctl print", "cherry-agent import-state",
        ], "calls: \(b.log(from: mark))")
        #expect(b.log(from: mark)[1] == "launchctl bootout \(node)")
        #expect(b.log(from: mark)[3] == "cherry-agent import-state \(b.node.path)/state.json")
        #expect(b.mode == "live" && b.loaded == [agentLabel])
        #expect(agent.process.isRunning && agent.process.processIdentifier == pid, "agent printed: \(agent.output.text)")

        // Undo: mode off and the Node job back in launchd.
        mark = b.log().count
        let undo = try b.kit("undo")
        #expect(undo.status == 0, "printed: \(undo.out)")
        #expect(b.log(from: mark) == ["launchctl bootstrap gui/\(b.uid) \(b.launchAgents.path)/test.node.plist"])
        #expect(b.mode == "off" && b.loaded == ["test.node", agentLabel])

        // Switch again, with the same agent still up.
        mark = b.log().count
        let second = try b.kit("switch")
        #expect(second.status == 0, "printed: \(second.out)")
        #expect(b.log(from: mark).contains("launchctl bootout \(node)") && b.log(from: mark).contains("cherry-agent import-state \(b.node.path)/state.json"))
        #expect(b.mode == "live" && b.loaded == [agentLabel])

        // The Swift engine, live, takes the To Do card to merged. T3 and gh are fakes; the gh port is the real GHPullRequests.
        let pr = FakePR(url: "https://github.com/acme/pilot/pull/42", head: "e2e5e7a1b2c3d4f5", base: "main")
        try b.pr(pr)
        let clock = E2EClock(Date())
        let storeClock = clock
        let store = try Store(path: b.support.appendingPathComponent("cherry-flow.sqlite").path, now: { storeClock.now })
        let t3 = E2ET3(), loop = b.loop(store: store, t3: t3, clock: clock)
        let cards = DispatcherBoardStore(store: store)
        #expect(try await cards.card("CF-1")?.list == .toDo)
        try await drive(loop, t3: t3, clock: clock, pr: pr.url) { try await cards.card("CF-1")?.list == .done }
        #expect(loop.mode == .live)
        #expect(try await cards.card("CF-1")?.list == .done)
        let merges = b.ghCalls.filter { $0.hasPrefix("pr merge") }
        #expect(merges == ["pr merge \(pr.url) --squash --match-head-commit=\(pr.head)"], "gh: \(b.ghCalls)")
        let state = try #require(try SQLiteStateStore(store: store).load())
        let record = try #require(try DispatcherState.decoder().decode(DispatcherState.self, from: state).cards["CF-1"])
        #expect(record.phase == .done && record.verifiedHead == pr.head && record.pr == pr.url)
        let moves = try store.changes(since: .distantPast).filter { $0.card == "CF-1" && $0.kind == "move" }
        #expect(moves.count >= 3 && moves.allSatisfy { $0.author == "dispatcher" }, "moves: \(moves)")
        #expect(t3.calls.contains { $0.hasPrefix("start DSP CF-1 build on pilot with claudeAgent") } && t3.calls.contains { $0.hasPrefix("start DSP CF-1 verify on pilot with codex") })
        let events = read(b.support.appendingPathComponent("events.jsonl"))
        #expect(events.contains(#""act":"MERGE \#(pr.url) @ e2e5e7a""#), "events.jsonl: \(events)")

        // The live agent serves the card where the engine left it.
        let lists = try appBoard(AgentWriteGate(socket: CherryApp.defaultSocket(home: b.home)))
        #expect(lists.first { $0.name == "Done" }?.cards.contains { $0.id == "CF-1" } == true)
    }

    // MARK: S3

    @Test("S3 a clean Mac installs and merges a sandbox card") func s3CleanMac() async throws {
        let b = try Bench()
        defer { b.close() }
        let fm = FileManager.default
        for folder in ["OpenBot", "t3-tots"] { #expect(!fm.fileExists(atPath: b.home.appendingPathComponent(folder).path)) }
        for dir in (b.env["PATH"] ?? "").split(separator: ":") { #expect(!fm.isExecutableFile(atPath: "\(dir)/node"), "node in \(dir)") }
        let paths = try b.agent(["paths"])
        #expect(paths.out.contains("data \(b.support.path)\n") && paths.out.contains("socket \(b.support.path)/agent.sock\n"), "printed: \(paths.out)")

        // Install on a Mac that never had an agent: nothing to stop, the job is loaded and started.
        let agentPath = try agentBinary().path
        let plist = launchAgentPlist(label: agentLabel, home: b.home), copy = installedAgentPath(home: b.home)
        let plan = installPlan(uid: b.uid, home: b.home, appAgent: agentPath, running: nil)
        #expect(!plan.contains { if case .bootout = $0 { true } else { false } })
        #expect(plan.contains(.copy(from: agentPath, to: copy)) && plan.contains(.bootstrap(domain: "gui/\(b.uid)", plist: plist)))
        #expect(try b.install(migrate: nil) == .done)
        #expect(b.log() == ["launchctl print gui/\(b.uid)/\(agentLabel)", "launchctl bootstrap gui/\(b.uid) \(plist)", "launchctl kickstart -k gui/\(b.uid)/\(agentLabel)"])
        #expect(b.loaded == [agentLabel] && fm.isExecutableFile(atPath: copy))

        // Add project… on an invented sandbox repo.
        let sandbox = b.home.appendingPathComponent("dev/widget")
        try write("# Widget\n", sandbox.appendingPathComponent("README.md"))
        let git = "git -c user.name=Robin -c user.email=robin@example.invalid -c commit.gpgsign=false"
        let made = try run("/bin/bash", ["-c", "git init -q -b main && git remote add origin https://github.com/sandbox-co/widget.git && \(git) add -A && \(git) commit -q -m 'feat: first'"], env: b.env, in: sandbox)
        try #require(made.status == 0, "git printed: \(made.out)")
        let detected = detectFolder(sandbox, runner: ProcessRunner(environment: b.env))
        #expect(detected.github == "sandbox-co/widget" && detected.baseBranch == "main")
        let entry = AddedRepo(business: "sandbox-co", t3Project: "widget", localPath: sandbox.path, baseBranch: detected.baseBranch, requireCi: !detected.ciFiles.isEmpty,
                              builder: ResolvedPick(provider: "claudeAgent", model: "opus-x"), verifier: ResolvedPick(provider: "codex", model: "gpt-x"))
        try registerAddedRepos(AddedProject(business: "sandbox-co", wip: DispatcherDefaults.wip, repos: ["sandbox-co/widget": entry]), support: b.support, owner: { "Robin Doe" })
        let file = try Data(contentsOf: b.support.appendingPathComponent("dispatcher.json"))
        guard case .success(let config) = DispatcherConfig.load(file) else { Issue.record("dispatcher.json fails the dispatcher's checks"); return }
        #expect(config.owner == "Robin Doe" && config.mode == .live)
        #expect(config.businesses["sandbox-co"]?.wip == DispatcherDefaults.wip && config.repos["sandbox-co/widget"]?.business == "sandbox-co")
        #expect(config.repos["sandbox-co/widget"]?.level == .c && config.repos["sandbox-co/widget"]?.localPath == sandbox.path)

        // A card of the new project, To Do to merged into its feature branch, on the fake clock.
        let board = b.home.appendingPathComponent("board.json"), actions = b.home.appendingPathComponent("actions.json")
        try write(boardExport([("[sandbox-co] Widget button", "To Do", "Type: build\nRepo: sandbox-co/widget · Path: src\nBase: feature/widget\n## Goal\nA button.")],
                              made: Date().addingTimeInterval(-600)), board)
        try write("[]", actions)
        #expect(try b.agent(["import", "--board", board.path, "--actions", actions.path]).status == 0)
        let pr = FakePR(url: "https://github.com/sandbox-co/widget/pull/1", head: "c0ffee1234abcd56", base: "feature/widget")
        try b.pr(pr)
        let start = Date(), clock = E2EClock(start)
        let storeClock = clock
        let store = try Store(path: b.support.appendingPathComponent("cherry-flow.sqlite").path, now: { storeClock.now })
        let t3 = E2ET3(), loop = b.loop(store: store, t3: t3, clock: clock), cards = DispatcherBoardStore(store: store)
        try await drive(loop, t3: t3, clock: clock, pr: pr.url) { try await cards.card("CF-1")?.list == .done }
        #expect(try await cards.card("CF-1")?.list == .done)
        #expect(clock.now.timeIntervalSince(start) < 90 * 60, "took \(clock.now.timeIntervalSince(start) / 60) min")
        #expect(b.ghCalls.filter { $0.hasPrefix("pr merge") } == ["pr merge \(pr.url) --merge --match-head-commit=\(pr.head)"], "gh: \(b.ghCalls)")
        #expect(t3.calls.contains { $0.hasPrefix("start DSP CF-1 build on widget") })

        #if os(macOS)
        // release.sh with a fake build: zip, SHA-256 and notes, and no `gh release`.
        let rig = b.home.appendingPathComponent("release"), repo = rig.appendingPathComponent("repo"), dest = rig.appendingPathComponent("out")
        try fm.createDirectory(at: repo.appendingPathComponent("scripts"), withIntermediateDirectories: true)
        try fm.copyItem(at: repoRoot.appendingPathComponent("scripts/release.sh"), to: repo.appendingPathComponent("scripts/release.sh"))
        try write("0.1.0\n", repo.appendingPathComponent("VERSION"))
        try write("#!/usr/bin/env bash\necho \"fake check-private\"\n", repo.appendingPathComponent("scripts/check-private.sh"), executable: true)
        try write("""
        #!/usr/bin/env bash
        set -euo pipefail
        [ "$1" = --dest ] || exit 3
        APP="$2/Cherry Flow.app"
        rm -rf "$APP"; mkdir -p "$APP/Contents/MacOS"
        echo 'int main(void){return 0;}' > "$2/m.c"
        cc -arch arm64 -o "$2/m" "$2/m.c"
        for x in CherryFlow cherry-flow cherry-agent; do cp "$2/m" "$APP/Contents/MacOS/$x"; done
        rm "$2/m" "$2/m.c"
        printf '%s' '<?xml version="1.0" encoding="UTF-8"?><!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd"><plist version="1.0"><dict><key>CFBundleIdentifier</key><string>app.cherryflow.e2e</string><key>CFBundleExecutable</key><string>CherryFlow</string><key>CFBundlePackageType</key><string>APPL</string></dict></plist>' > "$APP/Contents/Info.plist"
        codesign --force --sign - "$APP/Contents/MacOS/cherry-flow"
        codesign --force --sign - "$APP/Contents/MacOS/cherry-agent"
        codesign --force --sign - "$APP"
        """, rig.appendingPathComponent("build-app.sh"), executable: true)
        let commits = try run("/bin/bash", ["-c", "git init -q && \(git) add -A && \(git) commit -q -m 'feat: the sandbox release' && \(git) tag v0.0.9 && echo x > n.txt && \(git) add n.txt && \(git) commit -q -m 'fix: the widget button'"], env: b.env, in: repo)
        try #require(commits.status == 0, "git printed: \(commits.out)")
        var env = b.env
        env["CHERRY_FLOW_BUILD_APP"] = rig.appendingPathComponent("build-app.sh").path
        let release = try run("/bin/bash", [repo.appendingPathComponent("scripts/release.sh").path, "--skip-tests", "--dest", dest.path], env: env, in: rig)
        #expect(release.status == 0, "printed: \(release.out)")
        let zip = dest.appendingPathComponent("Cherry-Flow-0.1.0.zip"), notes = dest.appendingPathComponent("Cherry-Flow-0.1.0-notes.md")
        #expect(fm.fileExists(atPath: zip.path))
        let sum = try run("/usr/bin/shasum", ["-a", "256", zip.path], env: b.env).out.split(separator: " ").first.map(String.init) ?? ""
        #expect(sum.count == 64 && release.out.contains("SHA-256: \(sum)"), "printed: \(release.out)")
        #expect(read(notes) == "- fix: the widget button\n")
        #expect(release.out.contains("Nothing was published."))
        #expect(!b.ghCalls.contains { $0.split(separator: " ").contains("release") }, "gh: \(b.ghCalls)")
        #endif
    }

    // MARK: S4

    @Test("S4 the app reads the agent with the same column counts") func s4AppReadsTheAgent() throws {
        let b = try Bench()
        defer { b.close() }
        let fixture: [(list: String, count: Int)] = [("To Do", 2), ("Ready", 1), ("Building", 3), ("Verifying", 2), ("Needs you", 2), ("Done", 4), ("Backlog", 1), ("Discarded", 1)]
        var cards: [(title: String, list: String, desc: String)] = []
        for (list, n) in fixture { for i in 1...n { cards.append(("[Alpha] \(list) \(i)", list, pilotDesc)) } }
        let made = Date().addingTimeInterval(-2 * 3_600), asked = Date().addingTimeInterval(-30 * 60)
        let ask = cards.firstIndex { $0.list == "Needs you" }!
        let askID = String(format: "%08x", Int(made.timeIntervalSince1970) + ask) + String(format: "%016x", ask + 1), askShort = String(format: "E2e%05d", ask + 1)
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let board = b.home.appendingPathComponent("board.json"), actions = b.home.appendingPathComponent("actions.json")
        try write(boardExport(cards, made: made), board)
        try write(#"[{"type":"commentCard","date":"\#(iso.string(from: asked))","data":{"text":"Dispatcher | Sergio ask: Keep the CSV export, or move to JSON?","card":{"id":"\#(askID)"}}}]"#, actions)
        let imported = try b.agent(["import", "--board", board.path, "--actions", actions.path])
        try #require(imported.status == 0, "import printed: \(imported.out)")
        let ms = Int(asked.timeIntervalSince1970 * 1000)
        let state = b.home.appendingPathComponent("state.json")
        try write(#"{"cards":{"\#(askShort)":{"shortLink":"\#(askShort)","repo":"acme/pilot","business":"Alpha","phase":"asking","askAt":\#(ms),"phaseAt":\#(ms),"startedAt":\#(ms - 3_600_000)}}}"#, state)
        let seeded = try b.agent(["import-state", state.path])
        #expect(seeded.out.contains("imported 1, unknown 0"), "printed: \(seeded.out)")
        try write(#"{"t":"\#(iso.string(from: Date()))","card":"CF-3","from":"starting","to":"building"}"# + "\n", b.support.appendingPathComponent("events.jsonl"))

        let agent = try ServingAgent(env: b.env)
        defer { agent.stop() }
        let gate = AgentWriteGate(socket: CherryApp.store(config: nil, home: b.home).socket)
        #expect(gate.versionState() == .match)

        // The snapshot the app builds: the fixture's counts per column, and the dispatcher's events from <data>/events.jsonl.
        let lists = try appBoard(gate)
        let files = dispatcherReadFiles(data: b.support, legacy: nil, mode: .live)
        #expect(files.events == b.support.appendingPathComponent("events.jsonl"))
        let (dispatcher, events) = try readDispatcherSnapshot(files)
        #expect(!events.isEmpty && dispatcher.events.count == 1)
        let snapshot = buildSnapshot(trello: lists, dispatcher: dispatcher, t3: nil, now: Date())
        for kind in ListKind.columns {
            #expect(snapshot.tasks(in: kind).count == fixture.first { $0.list == kind.rawValue }?.count, "\(kind.rawValue)")
        }
        #expect(lists.map(\.cards.count).reduce(0, +) == cards.count)

        // A decision's answer goes through agent/answer, as the user's own comment.
        let card = "CF-\(ask + 1)"
        let commentsRoute = try #require(agentRoute(CherryApp.reader(config: nil).comments(card: card)))
        guard case .answered(200, let data) = gate.send(commentsRoute) else { Issue.record("comments read failed"); return }
        let question = try #require(latestAsk(try decodeComments(data)))
        #expect(question.text == "Keep the CSV export, or move to JSON?")
        let answer = CherryWriter().answer(card: card, text: "Keep the CSV export.", ask: question)
        #expect(answer.url?.path == "/agent/answer")
        let sent = gate.send(try #require(agentRoute(answer)))
        guard case .answered(200, _) = sent else { Issue.record("the answer was not taken: \(sent)"); return }
        guard case .answered(200, let after) = gate.send(commentsRoute) else { Issue.record("comments read failed"); return }
        #expect(try decodeComments(after).max { $0.at < $1.at }?.text == "Keep the CSV export.")
        let changes = try b.agent(["changes", "--since", "2000-01-01T00:00:00Z"])
        #expect(changes.out.contains("\t\(card)\tcomment\tuser\tKeep the CSV export."), "changes: \(changes.out)")

        // No Trello path: every request the app made is for the agent's socket, and no source names Trello's API.
        for r in [CherryApp.reader(config: nil).board(), CherryApp.reader(config: nil).comments(card: card), answer, CherryWriter().move(card: card, toList: "l1")] {
            #expect(r.url?.host == "cherry-agent" && agentRoute(r) != nil)
        }
        let sources = FileManager.default.enumerator(at: repoRoot.appendingPathComponent("Sources"), includingPropertiesForKeys: nil)
        var named: [String] = []
        while let url = sources?.nextObject() as? URL {
            if url.pathExtension == "swift", read(url).lowercased().contains("api.trello.com") { named.append(url.lastPathComponent) }
        }
        #expect(named.isEmpty, "Trello's API named in \(named)")
    }
}
