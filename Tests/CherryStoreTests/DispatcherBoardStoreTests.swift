import Foundation
import Testing
import CherryCore
@testable import CherryStore
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

// CF-369: the Swift dispatcher's board and state in the agent's SQLite, and `cherry-agent import-state`. Every sample is invented.

/// Short, so the socket path fits in sun_path.
private func shortFolder() throws -> URL {
    let dir = URL(fileURLWithPath: "/tmp").appendingPathComponent("cf-ds-\(UUID().uuidString.prefix(8))")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

/// Where SwiftPM put `cherry-agent`: next to the test bundle or in `.build/debug`.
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

/// A `cherry-agent serve` that keeps running until stopped.
private final class RunningAgent {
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

// Trello-shaped ids: 8 hex digits of creation time, then 16 more. CF ids follow creation order.
private let idA = "65000001aaaaaaaaaaaaaaaa", idB = "65000002bbbbbbbbbbbbbbbb", idC = "65000003cccccccccccccccc"
private let export = """
{"id":"b0000000000000000000beef","name":"Board",
 "lists":[{"id":"l-todo","name":"To Do","closed":false,"pos":1},{"id":"l-ready","name":"Ready","closed":false,"pos":2},
          {"id":"l-build","name":"Building","closed":false,"pos":3},{"id":"l-verify","name":"Verifying","closed":false,"pos":4},
          {"id":"l-done","name":"Done","closed":false,"pos":5}],
 "labels":[],
 "cards":[
  {"id":"\(idA)","shortLink":"Abcd1234","name":"[Storefront] Checkout page","desc":"Repo: acme/storefront","idList":"l-build","pos":1,"idLabels":[],"closed":false},
  {"id":"\(idB)","shortLink":"Bcde2345","name":"[Storefront] Cart totals","desc":"Repo: acme/storefront","idList":"l-done","pos":1,"idLabels":[],"closed":false},
  {"id":"\(idC)","shortLink":"Cdef3456","name":"[Storefront] Search box","desc":"Repo: acme/storefront","idList":"l-ready","pos":1,"idLabels":[],"closed":false}
 ]}
"""

/// A store in a real SQLite file, with the three invented cards.
private func seeded(_ path: String) throws -> Store {
    let s = try Store(path: path)
    _ = try s.importBoard(Data(export.utf8), actions: Data("[]".utf8))
    return s
}

/// Node's state.json: three known cards (by Trello id, by short id, by CF id; one already in Done) and one the store never had.
private let stateJSON = """
{"cards":{
  "\(idA)":{"shortLink":"Abcd1234","business":"Storefront","repo":"acme/storefront","phase":"building","phaseAt":1796731200000,"startedAt":1796730000000,"nudges":2,"sendBacks":0,"blocked":0,"ciFixes":1,"thread":"thread-one"},
  "Bcde2345":{"shortLink":"Bcde2345","business":"Storefront","phase":"done","phaseAt":1796700000000,"nudges":0,"pr":"https://github.com/acme/storefront/pull/7"},
  "CF-3":{"shortLink":"Cdef3456","business":"Storefront","phase":"verifying","phaseAt":1796731000000,"authors":["claudeAgent"]},
  "65000009ffffffffffffffff":{"shortLink":"Gone9999","business":"Storefront","phase":"building","phaseAt":1796731100000}
 },
 "groom":{},
 "lastTick":1796731200000}
"""

private func object(_ text: String) throws -> [String: Any] { try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]) }
private func nodeRecords() throws -> [String: Any] { try #require(try object(stateJSON)["cards"] as? [String: Any]) }

@Suite(.serialized) struct DispatcherBoardStoreTests {
    @Test("T15 native board: CF ids, legacy short ids, authored comments") func nativeBoard() async throws {
        let home = try shortFolder()
        defer { try? FileManager.default.removeItem(at: home) }
        let store = try seeded(home.appendingPathComponent("cards.sqlite").path)
        let board = DispatcherBoardStore(store: store)

        let byCF = try #require(try await board.card("CF-1"))
        let byShort = try #require(try await board.card("Abcd1234"))
        #expect(byCF == byShort)
        #expect(byCF.id == "CF-1" && byCF.shortId == "Abcd1234" && byCF.list == .building && byCF.title == "[Storefront] Checkout page")
        #expect(try await board.card("Nope0000") == nil)

        let open = try await board.openCards()
        #expect(Set(open.map(\.id)) == ["CF-1", "CF-2", "CF-3"])
        #expect(open.first { $0.id == "CF-3" }?.list == .ready)

        try await board.move("Abcd1234", to: .verifying)
        #expect(try await board.card("CF-1")?.list == .verifying)

        try await board.comment("CF-1", "Dispatcher | moved to Verifying")
        let comments = try await board.comments("Abcd1234")
        #expect(comments.map(\.text) == ["Dispatcher | moved to Verifying"])
        let raw = try #require(try JSONSerialization.jsonObject(with: store.comments("CF-1")) as? [[String: Any]])
        #expect((raw.first?["memberCreator"] as? [String: Any])?["username"] as? String == "dispatcher")

        try await board.label("CF-1", "needs-review")
        try await board.label("CF-1", "needs-review")
        #expect(try await board.card("CF-1")?.labels == ["needs-review"])

        try await board.setDesc("CF-1", "Repo: acme/storefront\nPR: none")
        #expect(try await board.card("CF-1")?.desc == "Repo: acme/storefront\nPR: none")

        let made = try #require(try await board.createCard(title: "[Storefront] Follow-up", desc: "Repo: acme/storefront", list: .toDo))
        #expect(made.id == "CF-4" && made.shortId == nil && made.list == .toDo)
        #expect(try store.changes(since: .distantPast).filter { $0.card == "CF-4" }.map(\.author) == ["dispatcher"])
    }

    @Test("import-state copies Node records 1:1") func importCopies() throws {
        let home = try shortFolder()
        defer { try? FileManager.default.removeItem(at: home) }
        let store = try seeded(home.appendingPathComponent("cards.sqlite").path)
        let result = try store.importDispatcherState(Data(stateJSON.utf8))
        #expect(result.imported == 3)
        #expect(result.unknown == ["Gone9999"])

        let rows = try store.dispatcherRecords()
        #expect(Set(rows.keys) == ["CF-1", "CF-2", "CF-3"])
        let node = try nodeRecords()
        for (cf, key) in [("CF-1", idA), ("CF-2", "Bcde2345"), ("CF-3", "CF-3")] {
            let mine = try object(try #require(rows[cf]))
            let theirs = try #require(node[key] as? [String: Any])
            #expect(Set(mine.keys) == Set(theirs.keys), "\(cf)")
            #expect(NSDictionary(dictionary: mine).isEqual(to: theirs), "\(cf)")
        }

        // The state store gives the engine the same records back, under CF ids, with the other sections kept.
        let loaded = try #require(try SQLiteStateStore(store: store).load())
        let root = try #require(try JSONSerialization.jsonObject(with: loaded) as? [String: Any])
        #expect(Set((root["cards"] as? [String: Any] ?? [:]).keys) == ["CF-1", "CF-2", "CF-3"])
        #expect(root["lastTick"] as? Int == 1796731200000)

        // A second import replaces the first; it never adds to it.
        _ = try store.importDispatcherState(Data(#"{"cards":{"CF-2":{"shortLink":"Bcde2345","phase":"done"}}}"#.utf8))
        #expect(Set(try store.dispatcherRecords().keys) == ["CF-2"])
    }

    @Test("import-state: the state store saves and loads the engine's state") func stateStoreRoundTrip() throws {
        let store = try seeded(":memory:")
        let state = SQLiteStateStore(store: store)
        #expect(try state.load() == nil)
        try state.save(Data(#"{"cards":{"CF-1":{"phase":"building","nudges":1},"CF-3":{"phase":"verifying"}},"lastTick":5}"#.utf8))
        try state.save(Data(#"{"cards":{"CF-1":{"phase":"verifying","nudges":1}},"lastTick":6}"#.utf8))
        let saved = try #require(try state.load())
        let root = try #require(try JSONSerialization.jsonObject(with: saved) as? [String: Any])
        let cards = try #require(root["cards"] as? [String: Any])
        #expect(Set(cards.keys) == ["CF-1"])
        #expect((cards["CF-1"] as? [String: Any])?["phase"] as? String == "verifying")
        #expect(root["lastTick"] as? Int == 6)
    }

    @Test("import-state goes through a running agent") func throughAgent() throws {
        let home = try shortFolder()
        defer { try? FileManager.default.removeItem(at: home) }
        let db = home.appendingPathComponent("data/cards.sqlite").path, socket = home.appendingPathComponent("s/agent.sock").path
        try FileManager.default.createDirectory(atPath: (db as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        do { _ = try seeded(db) }
        let file = home.appendingPathComponent("state.json")
        try Data(stateJSON.utf8).write(to: file)

        let agent = try RunningAgent(home: home, db: db, socket: socket)
        defer { agent.stop() }
        try #require(agent.output.text.contains("CherryAgent on "), "agent printed: \(agent.output.text)")
        let folder = (db as NSString).deletingLastPathComponent
        guard case .busy(let before) = try AgentLock.take(folder: folder) else { Issue.record("the agent should hold agent.lock"); return }
        #expect(before == agent.process.processIdentifier)

        let (status, printed) = try runAgent(home, ["import-state", file.path, "--db", db, "--socket", socket])
        #expect(status == 0, "printed: \(printed)")
        #expect(printed.contains("imported 3, unknown 1"), "printed: \(printed)")
        #expect(printed.contains("Gone9999"), "printed: \(printed)")

        #expect(agent.process.isRunning)
        #expect(AgentServer.answers(socket))
        guard case .busy(let after) = try AgentLock.take(folder: folder) else { Issue.record("the agent should still hold agent.lock"); return }
        #expect(after == agent.process.processIdentifier)

        agent.stop()
        let rows = try Store(path: db).dispatcherRecords()
        #expect(Set(rows.keys) == ["CF-1", "CF-2", "CF-3"])
    }

    @Test("import-state with no agent takes the lock") func withoutAgent() throws {
        let home = try shortFolder()
        defer { try? FileManager.default.removeItem(at: home) }
        let db = home.appendingPathComponent("data/cards.sqlite").path, socket = home.appendingPathComponent("s/agent.sock").path
        try FileManager.default.createDirectory(atPath: (db as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        do { _ = try seeded(db) }
        let file = home.appendingPathComponent("state.json")
        try Data(stateJSON.utf8).write(to: file)

        // Nobody serves: it imports itself, under the lock.
        let (status, printed) = try runAgent(home, ["import-state", file.path, "--db", db, "--socket", socket])
        #expect(status == 0, "printed: \(printed)")
        #expect(printed.contains("imported 3, unknown 1"), "printed: \(printed)")
        #expect(Set(try Store(path: db).dispatcherRecords().keys) == ["CF-1", "CF-2", "CF-3"])

        // The lock is held (here, by this test) and no socket answers: exit 75, database untouched.
        let folder = (db as NSString).deletingLastPathComponent
        guard case .held(let lock) = try AgentLock.take(folder: folder) else { Issue.record("the test should take agent.lock"); return }
        usleep(1_100_000) // so a write would show in the mtime
        let before = try #require(mtime(db))
        let (held, said) = try runAgent(home, ["import-state", file.path, "--db", db, "--socket", socket])
        withExtendedLifetime(lock) {}
        #expect(held == 75, "printed: \(said)")
        #expect(mtime(db) == before)
        #expect(!said.contains("imported 3"))
        #expect(said.contains("agent.lock is held"), "printed: \(said)")
    }
}
