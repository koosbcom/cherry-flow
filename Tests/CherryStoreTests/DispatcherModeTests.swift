import Foundation
import Testing
import CherryCore
@testable import CherryStore
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

// CF-363: cherry-agent runs under launchd and never twice. A second `serve` leaves the database and the socket alone. Every sample is invented.

/// Short, so the socket path fits in sun_path.
private func shortFolder() throws -> URL {
    let dir = URL(fileURLWithPath: "/tmp").appendingPathComponent("cf-dm-\(UUID().uuidString.prefix(8))")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

/// Where SwiftPM put `cherry-agent`: next to the test bundle.
private func agentBinary() throws -> URL {
    var places: [URL] = Bundle.allBundles.map(\.bundleURL).filter { $0.pathExtension == "xctest" }.map { $0.deletingLastPathComponent() }
    places.append(URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent())
    places.append(URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(".build/debug"))
    let found = places.map { $0.appendingPathComponent("cherry-agent") }.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    return try #require(found, "cherry-agent is not built; run swift build first")
}

private final class Output: @unchecked Sendable {
    private let lock = NSLock(); private var data = Data()
    func append(_ d: Data) { lock.lock(); data.append(d); lock.unlock() }
    var text: String { lock.lock(); defer { lock.unlock() }; return String(decoding: data, as: UTF8.self) }
}

/// A `cherry-agent serve` that keeps running until stopped. The PATH is launchd's, not the shell's.
private final class FirstAgent {
    let process = Process(), output = Output()
    private let pipe = Pipe()
    init(home: URL, db: String, socket: String) throws {
        process.executableURL = try agentBinary()
        process.arguments = ["serve", "--db", db, "--socket", socket, "--dispatcher", home.appendingPathComponent("no-dispatcher").path]
        process.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin"]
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
    }
    func stop() {
        pipe.fileHandleForReading.readabilityHandler = nil
        if process.isRunning { process.terminate() }
        process.waitUntilExit()
    }
}

private func runAgent(_ home: URL, _ args: [String]) throws -> (Int32, String) {
    let p = Process()
    p.executableURL = try agentBinary()
    p.arguments = args
    p.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin"]
    let out = Pipe()
    p.standardOutput = out
    p.standardError = out
    try p.run()
    let data = out.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return (p.terminationStatus, String(decoding: data, as: UTF8.self))
}

private func mtime(_ path: String) -> Date? { (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date }

@Suite(.serialized) struct DispatcherModeTests {
    @Test("T25 a second agent refuses to start") func secondAgent() throws {
        let home = try shortFolder()
        defer { try? FileManager.default.removeItem(at: home) }
        let db = home.appendingPathComponent("data/cards.sqlite").path, socket = home.appendingPathComponent("s/agent.sock").path
        let first = try FirstAgent(home: home, db: db, socket: socket)
        defer { first.stop() }
        try #require(first.output.text.contains("CherryAgent on "), "first agent printed: \(first.output.text)")
        usleep(300_000) // let the first one finish its start-up writes
        let before = try #require(mtime(db))

        let (status, printed) = try runAgent(home, ["serve", "--db", db, "--socket", socket, "--dispatcher", home.appendingPathComponent("no-dispatcher").path])
        #expect(status == 75)
        #expect(printed.contains("another cherry-agent is running (pid \(first.process.processIdentifier))"), "printed: \(printed)")
        #expect(!printed.contains("CherryAgent on "))
        #expect(mtime(db) == before)
        #expect(FileManager.default.fileExists(atPath: socket))
        #expect(AgentServer.answers(socket))
        #expect(first.process.isRunning)
        #expect(FileManager.default.fileExists(atPath: home.appendingPathComponent("data/agent.lock").path))
    }

    @Test("T25 a socket in use stops a second agent with another database, before it opens one") func socketInUse() throws {
        let home = try shortFolder()
        defer { try? FileManager.default.removeItem(at: home) }
        let socket = home.appendingPathComponent("s/agent.sock").path
        let first = try FirstAgent(home: home, db: home.appendingPathComponent("one/cards.sqlite").path, socket: socket)
        defer { first.stop() }
        try #require(first.output.text.contains("CherryAgent on "), "first agent printed: \(first.output.text)")

        let other = home.appendingPathComponent("two/cards.sqlite").path
        let (status, printed) = try runAgent(home, ["serve", "--db", other, "--socket", socket, "--dispatcher", home.appendingPathComponent("no-dispatcher").path])
        #expect(status == 75)
        #expect(printed.contains("another cherry-agent is running (pid"), "printed: \(printed)")
        #if canImport(Darwin)
        #expect(printed.contains("(pid \(first.process.processIdentifier))"), "printed: \(printed)")
        #endif
        #expect(!FileManager.default.fileExists(atPath: other))
        #expect(AgentServer.answers(socket))
    }

    @Test("T25 the lock is freed when the agent stops, so the next one starts") func lockFreed() throws {
        let home = try shortFolder()
        defer { try? FileManager.default.removeItem(at: home) }
        let db = home.appendingPathComponent("data/cards.sqlite").path, socket = home.appendingPathComponent("s/agent.sock").path
        let first = try FirstAgent(home: home, db: db, socket: socket)
        try #require(first.output.text.contains("CherryAgent on "), "first agent printed: \(first.output.text)")
        first.stop()
        let again = try FirstAgent(home: home, db: db, socket: socket)
        defer { again.stop() }
        #expect(again.output.text.contains("CherryAgent on "), "printed: \(again.output.text)")
    }

    @Test("T25 a lock held in process reports the holder's pid") func inProcess() throws {
        let folder = try shortFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        guard case .held = try AgentLock.take(folder: folder.path) else { Issue.record("the first take should hold the lock"); return }
        let file = folder.appendingPathComponent("agent.lock").path
        #expect(try String(contentsOfFile: file, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines) == "\(getpid())")
    }
}

// CF-383: `cherry-agent serve` runs DispatcherLoop in the mode dispatcher.json names. The loop drives the real agent's store in a
// temporary folder, with a socket answering beside it; T3 and gh are fakes, or the real GHPullRequests and EnvAccessCheck over a
// fake runner. Businesses, repos, threads and PRs are invented.

private let loopPR = "https://github.com/acme/pilot/pull/7"
private let loopHead = "abc1234def5678"

/// The board export a test agent starts from: every list, and the cards given.
private func loopExport(_ cards: [(id: String, list: String, desc: String)]) -> String {
    let lists = ["To Do", "Ready", "Building", "Verifying", "Needs you", "Done", "Backlog"].enumerated()
        .map { #"{"id":"l\#($0.offset)","name":"\#($0.element)","closed":false,"pos":\#($0.offset + 1)}"# }.joined(separator: ",")
    let ids = ["To Do": "l0", "Ready": "l1"]
    let rows = cards.enumerated().map { i, c in
        let desc = String(decoding: try! JSONEncoder().encode(c.desc), as: UTF8.self)
        return #"{"id":"6500000\#(i + 1)aaaaaaaaaaaaaaaaa","shortLink":"Lp\#(i + 1)xxxxx","name":"[Alpha] Pilot \#(c.id)","desc":\#(desc),"idList":"\#(ids[c.list]!)","pos":\#(i + 1),"idLabels":[],"closed":false}"#
    }.joined(separator: ",")
    return #"{"id":"b0000000000000000000beef","name":"Board","lists":[\#(lists)],"labels":[],"cards":[\#(rows)]}"#
}

private let pilotDesc = "Type: build\nRepo: acme/pilot · Path: src\n## Goal\nx"

/// The config the loop tests run: one business with a pilot repo that may merge by itself.
private func loopConfig(_ mode: DispatcherMode, pollSeconds: Int? = 1) -> DispatcherConfig {
    var c = DispatcherConfig()
    c.mode = mode
    c.owner = "Pat"
    c.pollSeconds = pollSeconds
    c.businesses = ["Alpha": DispatcherBusinessConfig(titlePrefix: "[Alpha]", wip: 2, autoMerge: ["acme/pilot"])]
    c.repos["acme/pilot"] = DispatcherRepoConfig(t3Project: "pilot", baseBranch: "main", level: .a, autoMerge: true, localPath: "/tmp/pilot",
                                                 builder: DispatcherPick(provider: "claudeAgent", model: "opus-x"),
                                                 verifier: DispatcherPick(provider: "codex", model: "gpt-x"), business: "Alpha")
    c.maxDiffLines = 400
    return c
}

private func writeConfig(_ c: DispatcherConfig, to url: URL) throws {
    try JSONEncoder().encode(c).write(to: url, options: .atomic)
}

/// A clock the test moves.
private final class LoopClock: Clock, @unchecked Sendable {
    private let lock = NSLock(); private var t = Date(timeIntervalSince1970: 1_796_212_800) // a Wednesday, 12:00 UTC
    var now: Date { lock.withLock { t } }
    func advance(_ minutes: Double) { lock.withLock { t = t.addingTimeInterval(minutes * 60) } }
}

private class Calls: @unchecked Sendable {
    private let lock = NSLock(); private var list: [String] = []
    var calls: [String] { lock.withLock { list } }
    func record(_ s: String) { lock.withLock { list.append(s) } }
    func locked<T>(_ f: () -> T) -> T { lock.withLock(f) }
}

private final class LoopT3: Calls, T3Threads, @unchecked Sendable {
    static let writes: Set<String> = ["start", "send", "answer", "stop", "settle", "switchModel"]
    private var statuses: [String: T3Status] = [:], replies: [String: String] = [:], started = 0
    var writeCalls: [String] { calls.filter { LoopT3.writes.contains(String($0.split(separator: " ").first ?? "")) } }
    func reply(_ thread: String, _ text: String, at: Date) { locked { replies[thread] = text; statuses[thread] = .finished(at: at) } }
    func start(_ s: T3Start) async throws -> String {
        let id: String = locked { started += 1; statuses["T\(started)"] = .working; return "T\(started)" }
        record("start \(s.title) -> \(id)"); return id
    }
    func send(_ thread: String, _ prompt: String) async throws { record("send \(thread)"); locked { statuses[thread] = .working } }
    func status(_ thread: String) async throws -> T3Status { record("status \(thread)"); return locked { statuses[thread] ?? .working } }
    func read(_ thread: String) async throws -> String { record("read \(thread)"); return locked { replies[thread] ?? "" } }
    func pending(_ thread: String) async throws -> [T3Pending] { record("pending \(thread)"); return [] }
    func answer(_ thread: String, request: String, text: String) async throws { record("answer \(thread)") }
    func stop(_ thread: String) async throws { record("stop \(thread)") }
    func stop(_ thread: String, reason: String) async throws { record("stop \(thread)") }
    func status(thread: String) async throws -> T3ThreadStatus { record("status \(thread) detail"); return T3ThreadStatus(state: "idle") }
    func settle(_ thread: String) async throws { record("settle \(thread)") }
    func limits() async throws -> [T3Limit] { record("limits"); return [] }
    func switchModel(_ thread: String, to pick: T3Pick) async throws { record("switchModel \(thread)") }
    func models(_ thread: String) async throws -> T3Pick { record("models \(thread)"); return T3Pick(provider: "claudeAgent", model: "opus-x") }
    func projects() async throws -> [T3Project] { record("projects"); return [T3Project(id: "p1", title: "pilot", path: "/tmp/pilot")] }
    func availableModels() async throws -> [String: [String]] { record("availableModels"); return [:] }
    func selfTest() async -> T3Health { record("selfTest"); return .ok("0.1.7") }
}

private final class LoopGH: Calls, GitHubPRs, @unchecked Sendable {
    var writeCalls: [String] { calls.filter { $0.hasPrefix("merge ") || $0.hasPrefix("rerunFailed ") } }
    func pr(_ url: String) async throws -> PRInfo {
        record("pr \(url)")
        return PRInfo(number: 7, headSha: loopHead, additions: 10, deletions: 2, changedFiles: 1, files: [PRFile(path: "src/x.ts", additions: 10, deletions: 2)])
    }
    func checks(_ url: String, requiredOnly: Bool) async throws -> [PRCheck] { record("checks \(url)"); return [PRCheck(bucket: "pass")] }
    func merge(_ url: String, head: String, method: MergeMethod) async throws { record("merge \(url) \(head) \(method.rawValue)") }
    func reviews(_ url: String) async throws -> PRReviews { record("reviews \(url)"); return PRReviews(headSha: loopHead) }
    func rerunFailed(_ url: String) async throws -> Int { record("rerunFailed \(url)"); return 0 }
}

/// The process runner the real GHPullRequests and EnvAccessCheck get: gh and security answered from memory.
private final class LoopRunner: Calls, CommandRunner, @unchecked Sendable {
    private var merged = false
    var commands: [[String]] = []
    func run(_ args: [String], in dir: URL) -> CommandResult {
        locked { commands.append(args) }
        record(args.joined(separator: " "))
        let ok = { (out: String) in CommandResult(status: 0, out: out, err: "") }
        if args.first == "/usr/bin/security" { return ok("") }
        guard args.first == "/opt/fake/gh" else { return CommandResult(status: 127, out: "", err: "not faked") }
        let rest = Array(args.dropFirst())
        if rest.starts(with: ["pr", "merge"]) { locked { merged = true }; return ok("") }
        if rest.starts(with: ["pr", "checks"]) { return ok(#"[{"name":"ci","bucket":"pass","link":""}]"#) }
        let state = locked { merged } ? "MERGED" : "OPEN"
        if rest.starts(with: ["pr", "view"]), rest.contains("reviews,headRefOid,state,mergeable") {
            return ok(#"{"reviews":[],"headRefOid":"\#(loopHead)","state":"\#(state)","mergeable":"MERGEABLE"}"#)
        }
        if rest.starts(with: ["pr", "view"]) {
            return ok(#"{"number":7,"state":"\#(state)","headRefOid":"\#(loopHead)","additions":10,"deletions":2,"files":[{"path":"src/x.ts","additions":10,"deletions":2}],"changedFiles":1,"mergedAt":null,"isDraft":false,"baseRefName":"main","mergeCommit":null}"#)
        }
        if rest.first == "api" { return ok("[]") }
        return ok("")
    }
}

/// A real agent in a temporary folder: its store seeded with `cards`, answering on a socket of its own.
private struct LoopWorld {
    let home: URL, data: URL, config: URL
    let store: Store
    let server: AgentServer
    let clock = LoopClock()
    let t3 = LoopT3(), gh = LoopGH(), runner = LoopRunner()
    let logged = Calls(), t3Made = Calls()

    init(_ cards: [(id: String, list: String, desc: String)]) throws {
        home = try shortFolder()
        data = home.appendingPathComponent("data")
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        config = data.appendingPathComponent("dispatcher.json")
        store = try Store(path: data.appendingPathComponent("cherry-flow.sqlite").path)
        _ = try store.importBoard(Data(loopExport(cards).utf8), actions: Data("[]".utf8))
        let store = store
        server = try AgentServer(socket: home.appendingPathComponent("s/agent.sock").path, router: Router(store: store, dispatcher: { nil }))
    }

    /// The loop over this agent. `realGitHub`: the real GHPullRequests and EnvAccessCheck on the fake runner, else the fakes.
    func loop(realGitHub: Bool = false) -> DispatcherLoop {
        let t3 = t3, t3Made = t3Made, logged = logged
        return DispatcherLoop(configURL: config, dataFolder: data, board: DispatcherBoardStore(store: store), state: SQLiteStateStore(store: store),
                              t3: { t3Made.record("t3"); return t3 }, runner: runner,
                              tools: DispatcherTools(gh: "/opt/fake/gh", aws: nil, security: "/usr/bin/security"),
                              github: realGitHub ? nil : gh, access: nil, clock: clock, secrets: [], log: { logged.record($0) })
    }

    var events: String { (try? String(contentsOf: data.appendingPathComponent("events.jsonl"), encoding: .utf8)) ?? "" }
    var shadowEvents: String { (try? String(contentsOf: data.appendingPathComponent("shadow-events.jsonl"), encoding: .utf8)) ?? "" }
    func list(_ id: String) async throws -> ListKind? { try await DispatcherBoardStore(store: store).card(id)?.list }

    /// Every row of every table, in a fixed order: equal before and after means nothing was written.
    func rows() throws -> String {
        let tables = try store.db.query("SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%' ORDER BY name").compactMap { $0[0].text }
        return try tables.map { t in
            "\(t):\n" + (try store.db.query("SELECT * FROM \"\(t)\"").map { $0.map { "\($0)" }.joined(separator: "|") }.sorted().joined(separator: "\n"))
        }.joined(separator: "\n")
    }

    func close() { server.close(); try? FileManager.default.removeItem(at: home) }
}

extension DispatcherModeTests {
    @Test("T24 shadow reads, writes nothing, logs intent") func shadowReadsOnly() async throws {
        let w = try LoopWorld([("A", "Ready", pilotDesc), ("B", "To Do", pilotDesc)])
        defer { w.close() }
        try writeConfig(loopConfig(.shadow), to: w.config)
        let before = try w.rows()
        let loop = w.loop()
        await loop.tick()
        await loop.tick()
        #expect(loop.mode == .shadow)
        #expect(try w.rows() == before, "the store changed in shadow")
        #expect(w.t3.writeCalls.isEmpty, "T3 writes: \(w.t3.writeCalls)")
        #expect(w.gh.writeCalls.isEmpty)
        #expect(w.t3.calls.contains("selfTest"), "shadow reads the real T3")
        #expect(w.shadowEvents.contains(#""act":"start builder CF-1 on acme/pilot","dry":true"#), "shadow-events: \(w.shadowEvents)")
        #expect(w.events.isEmpty)
        for line in w.shadowEvents.split(separator: "\n") { #expect((try? JSONSerialization.jsonObject(with: Data(line.utf8))) != nil, "not JSON: \(line)") }
    }

    @Test("off does nothing") func offDoesNothing() async throws {
        let w = try LoopWorld([("A", "Ready", pilotDesc)])
        defer { w.close() }
        try writeConfig(loopConfig(.off), to: w.config)
        let before = try w.rows()
        let loop = w.loop()
        await loop.tick()
        #expect(loop.mode == .off)
        #expect(w.t3.calls.isEmpty && w.gh.calls.isEmpty && w.runner.calls.isEmpty && w.t3Made.calls.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: w.data.appendingPathComponent("events.jsonl").path))
        #expect(!FileManager.default.fileExists(atPath: w.data.appendingPathComponent("shadow-events.jsonl").path))
        #expect(try w.rows() == before)
    }

    @Test("live moves a card") func liveMovesACard() async throws {
        let w = try LoopWorld([("A", "To Do", pilotDesc)])
        defer { w.close() }
        try writeConfig(loopConfig(.live), to: w.config)
        let loop = w.loop()
        await loop.tick()
        #expect(try await w.list("CF-1") == .building)
        w.clock.advance(1); w.t3.reply("T1", "done\nRESULT: PR \(loopPR)", at: w.clock.now)
        await loop.tick()
        await loop.tick()
        w.clock.advance(1); w.t3.reply("T2", "all good\nVERDICT: PASS", at: w.clock.now)
        await loop.tick()
        #expect(w.gh.writeCalls == ["merge \(loopPR) \(loopHead) squash"])
        #expect(try await w.list("CF-1") == .done)
        for to in ["starting", "building", "ci", "verifying", "done"] {
            #expect(w.events.contains(#""card":"CF-1""#) && w.events.contains(#""to":"\#(to)""#), "events.jsonl misses \(to): \(w.events)")
        }
        #expect(w.shadowEvents.isEmpty)
    }

    @Test("a rejected config keeps the loop on the old mode") func rejectedConfig() async throws {
        let w = try LoopWorld([("A", "Ready", pilotDesc)])
        defer { w.close() }
        try writeConfig(loopConfig(.shadow, pollSeconds: 7), to: w.config)
        let loop = w.loop()
        await loop.tick()
        #expect(loop.mode == .shadow)
        #expect(loop.pollSeconds == 7)
        let first = w.shadowEvents
        try Data(#"{"mode":"live","repos":{"acme/pilot":{"business":"Nobody"}}}"#.utf8).write(to: w.config)
        await loop.tick()
        #expect(loop.mode == .shadow)
        #expect(loop.pollSeconds == 7)
        #expect(w.logged.calls.contains { $0.hasPrefix("config rejected: ") }, "log: \(w.logged.calls)")
        #expect(w.t3.writeCalls.isEmpty && w.gh.writeCalls.isEmpty)
        #expect(w.events.isEmpty)
        #expect(w.shadowEvents.count > first.count, "the second tick still ran in shadow")
    }

    @Test("live wires the real gh and access ports") func liveWiresRealPorts() async throws {
        let w = try LoopWorld([("A", "To Do", pilotDesc + "\nNeeds access: Keychain `acme-deploy`")])
        defer { w.close() }
        try writeConfig(loopConfig(.live), to: w.config)
        let loop = w.loop(realGitHub: true)
        await loop.tick()
        let security = w.runner.commands.filter { $0.first == "/usr/bin/security" }
        #expect(security == [["/usr/bin/security", "find-generic-password", "-s", "acme-deploy"]])
        #expect(!security.joined().contains("-w") && !security.joined().contains("-g"))
        w.clock.advance(1); w.t3.reply("T1", "done\nRESULT: PR \(loopPR)", at: w.clock.now)
        await loop.tick()
        await loop.tick()
        w.clock.advance(1); w.t3.reply("T2", "all good\nVERDICT: PASS", at: w.clock.now)
        await loop.tick()
        #expect(w.runner.commands.contains(["/opt/fake/gh", "pr", "merge", loopPR, "--squash", "--match-head-commit=\(loopHead)"]), "gh: \(w.runner.calls)")
        #expect(try await w.list("CF-1") == .done)
    }
}
