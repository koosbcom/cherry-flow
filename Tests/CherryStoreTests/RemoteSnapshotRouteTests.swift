import Foundation
import Testing
import CherryCore
@testable import CherryStore
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

// GET remote/snapshot: the board and the waiting decisions for the iPad (CF-210). Every sample is invented.

private let noon = Date(timeIntervalSince1970: 1_796_731_200)
private func tid(_ minutesAgo: Double, _ tail: String) -> String { String(format: "%08x", Int(noon.timeIntervalSince1970 - minutesAgo * 60)) + tail }
private func ms(_ minutesAgo: Double) -> Int { Int((noon.timeIntervalSince1970 - minutesAgo * 60) * 1000) }

/// Short, so the socket path stays under the 104 bytes a Unix socket allows.
private func tempFolder() throws -> URL {
    let dir = URL(fileURLWithPath: "/tmp").appendingPathComponent("cf-rs-\(UUID().uuidString.prefix(8))")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

// Cards get CF ids in the order they were made: CF-1 waits for an answer, CF-2 is building, CF-3 is blocked twice, CF-4 depends on a card nobody knows.
private let board = """
{"id":"b1","lists":[{"id":"l-todo","name":"To Do","pos":1},{"id":"l-ready","name":"Ready","pos":2},{"id":"l-build","name":"Building","pos":3},
  {"id":"l-verify","name":"Verifying","pos":4},{"id":"l-need","name":"Needs Sergio","pos":5},{"id":"l-done","name":"Done","pos":6}],
 "cards":[{"id":"\(tid(120, "aaaaaaaaaaaaaaaa"))","shortLink":"Aaaa1111","name":"[Shop] Pick a payment provider","desc":"Repo: acme/shop\\nTopic: Payments","idList":"l-need","pos":1},
          {"id":"\(tid(90, "bbbbbbbbbbbbbbbb"))","shortLink":"Bbbb2222","name":"[Shop] Checkout page","desc":"Repo: acme/shop\\nTopic: Payments","idList":"l-build","pos":1},
          {"id":"\(tid(60, "cccccccccccccccc"))","shortLink":"Cccc3333","name":"[Shop] Refund flow","desc":"Repo: acme/shop","idList":"l-build","pos":2},
          {"id":"\(tid(30, "dddddddddddddddd"))","shortLink":"Dddd4444","name":"[Garden] Seed list","desc":"Repo: acme/garden\\nDepends on: D1 Zzzz9999","idList":"l-todo","pos":1}]}
"""

private let state = """
{"cards":{
  "CF-1":{"shortLink":"Aaaa1111","repo":"acme/shop","phase":"asking","phaseAt":\(ms(10) + 456),"askAt":\(ms(10) + 123),"pr":"https://github.com/acme/shop/pull/7","resume":{"to":"building"}},
  "CF-2":{"shortLink":"Bbbb2222","repo":"acme/shop","phase":"building","phaseAt":\(ms(20)),"builder":"thread-b"},
  "CF-3":{"shortLink":"Cccc3333","repo":"acme/shop","phase":"building","phaseAt":\(ms(40)),"builder":"thread-c","blocked":2}
}}
"""

private let question = "Builder asks: Stripe or Adyen for card payments?"

/// The test board in a store, with the dispatcher's question on CF-1.
private func filled(ask: String = question) throws -> Store {
    let s = try Store(path: ":memory:")
    _ = try s.importBoard(Data(board.utf8), actions: Data("[]".utf8))
    try s.comment("CF-1", "Dispatcher | Sergio ask: \(ask)\nReply with a comment on this card; I pass it on and resume.", by: .dispatcher, at: noon.addingTimeInterval(-10 * 60))
    return s
}

/// Milliseconds, as the dispatcher keeps its times.
private func iso(_ date: Date) -> String {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return f.string(from: date)
}

/// The dispatcher closure cherry-agent gives the router: state.json from a folder, nil when it can't be read.
private func dispatcher(_ folder: URL) -> () -> DispatcherData? {
    {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent("state.json")),
              let cards = try? loadState(data), let readiness = try? loadReadiness(data) else { return nil }
        return DispatcherData(cards: cards, readiness: readiness)
    }
}

/// An in-process agent with the loopback listener, serving on its own thread until stopped.
private final class Running: @unchecked Sendable {
    let server: AgentServer, socket: String
    let token: String
    private let lock = NSLock()
    private var stopped = false, done = false

    init(withState: Bool, store: Store? = nil, stateJSON: String = state) throws {
        let folder = try tempFolder()
        if withState { try Data(stateJSON.utf8).write(to: folder.appendingPathComponent("state.json")) }
        let devices = Devices(folder: folder)
        token = try devices.add(name: "Test iPad")
        socket = folder.appendingPathComponent("a.sock").path
        server = try AgentServer(socket: socket, router: Router(store: try store ?? filled(), dispatcher: dispatcher(folder), devices: devices, now: { noon }), remotePort: 0)
        Thread { [self] in
            while !self.isStopped { self.server.serveOne(waitingAtMost: 50) }
            self.lock.lock(); self.done = true; self.lock.unlock()
        }.start()
    }
    private var isStopped: Bool { lock.lock(); defer { lock.unlock() }; return stopped }
    var port: Int { server.remotePort ?? 0 }
    func stop() {
        lock.lock(); stopped = true; lock.unlock()
        while true { lock.lock(); let d = done; lock.unlock(); if d { break }; usleep(10_000) }
        server.close()
    }
}

private func raw(_ method: String, _ target: String, headers: [String: String] = [:]) -> Data {
    var head = "\(method) \(target) HTTP/1.1\r\nHost: 127.0.0.1\r\n"
    for (k, v) in headers.sorted(by: { $0.key < $1.key }) { head += "\(k): \(v)\r\n" }
    return Data((head + "Content-Length: 0\r\n\r\n").utf8)
}

private func tcp(_ port: Int, _ bytes: Data) throws -> (Int, Data) {
    let fd = socket(AF_INET, streamType, 0)
    guard fd >= 0 else { throw POSIXError(.EIO) }
    defer { _ = sysClose(fd) }
    var addr = sockaddr_in()
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = in_port_t(UInt16(port).bigEndian)
    addr.sin_addr.s_addr = UInt32(0x7f00_0001).bigEndian
    let ok = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
    guard ok == 0 else { throw POSIXError(.ECONNREFUSED) }
    return try exchange(fd, bytes)
}

private func unix(_ path: String, _ bytes: Data) throws -> (Int, Data) {
    let fd = socket(AF_UNIX, streamType, 0)
    guard fd >= 0 else { throw POSIXError(.EIO) }
    defer { _ = sysClose(fd) }
    var addr = AgentServer.address(path)
    let ok = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
    guard ok == 0 else { throw POSIXError(.ECONNREFUSED) }
    return try exchange(fd, bytes)
}

private func exchange(_ fd: Int32, _ bytes: Data) throws -> (Int, Data) {
    var limit = timeval(tv_sec: 10, tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
    _ = bytes.withUnsafeBytes { send(fd, $0.baseAddress, $0.count, 0) }
    var out = Data(), chunk = [UInt8](repeating: 0, count: 4096)
    while true { let n = recv(fd, &chunk, chunk.count, 0); if n <= 0 { break }; out.append(contentsOf: chunk[0..<n]) }
    let split = try #require(out.range(of: Data("\r\n\r\n".utf8)))
    let status = String(decoding: out[..<split.lowerBound], as: UTF8.self).split(separator: " ").dropFirst().first.flatMap { Int($0) } ?? 0
    return (status, Data(out[split.upperBound...]))
}

private func object(_ data: Data) throws -> [String: Any] { try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any]) }
private func cards(_ snapshot: [String: Any]) -> [[String: Any]] { ((snapshot["columns"] as? [[String: Any]]) ?? []).flatMap { ($0["cards"] as? [[String: Any]]) ?? [] } }
private func card(_ snapshot: [String: Any], _ id: String) -> [String: Any]? { cards(snapshot).first { $0["id"] as? String == id } }

/// The shared example of the route's JSON, which the iPad's tests decode too.
private let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/remote-snapshot.json")

@Suite(.serialized) struct RemoteSnapshotRouteTests {
    @Test("S1 a card waiting for an answer comes back in decisions over the listener") func decision() throws {
        let agent = try Running(withState: true)
        defer { agent.stop() }
        let (status, body) = try tcp(agent.port, raw("GET", "/remote/snapshot", headers: ["Authorization": "Bearer \(agent.token)"]))
        #expect(status == 200)
        let snapshot = try object(body)
        #expect(snapshot["dispatcher"] as? String == "ok")
        let decisions = try #require(snapshot["decisions"] as? [[String: Any]])
        #expect(decisions.count == 1)
        let d = try #require(decisions.first)
        #expect(d["card"] as? String == "CF-1")
        #expect(d["title"] as? String == "Pick a payment provider")
        #expect(d["project"] as? String == "Shop")
        #expect((d["question"] as? String)?.contains("Stripe or Adyen") == true)
        #expect(((d["options"] as? [[String: Any]]) ?? []).isEmpty == false)
        let window = try #require(d["answerWindow"] as? [String: Any])
        #expect(window["askAt"] as? String == iso(noon.addingTimeInterval(-10 * 60 + 0.123)))
        #expect(window["phaseAt"] as? String == iso(noon.addingTimeInterval(-10 * 60 + 0.456)))
        // Decoded back, it is the dispatcher's window to the millisecond.
        let decoder = ISO8601DateFormatter()
        decoder.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let askAt = try #require(decoder.date(from: window["askAt"] as? String ?? ""))
        #expect(abs(askAt.timeIntervalSince1970 - Double(ms(10) + 123) / 1000) < 0.000_5)
    }

    @Test("S2 without state.json: 200, no decisions, dispatcher unreadable, columns still from the store") func unreadable() throws {
        let agent = try Running(withState: false)
        defer { agent.stop() }
        let (status, body) = try tcp(agent.port, raw("GET", "/remote/snapshot", headers: ["Authorization": "Bearer \(agent.token)"]))
        #expect(status == 200)
        let snapshot = try object(body)
        #expect(snapshot["dispatcher"] as? String == "unreadable")
        #expect((snapshot["decisions"] as? [Any])?.isEmpty == true)
        #expect(Set(cards(snapshot).compactMap { $0["id"] as? String }) == ["CF-1", "CF-2", "CF-3", "CF-4"])
        #expect(((snapshot["columns"] as? [[String: Any]]) ?? []).compactMap { $0["kind"] as? String } == ListKind.columns.map(\.rawValue))
    }

    @Test("S3 running and stuck come back as buildSnapshot sets them") func runningAndStuck() throws {
        let agent = try Running(withState: true)
        defer { agent.stop() }
        let snapshot = try object(tcp(agent.port, raw("GET", "/remote/snapshot", headers: ["Authorization": "Bearer \(agent.token)"])).1)

        // The same inputs straight through buildSnapshot, as the Mac computes them.
        let store = try filled()
        let expected = buildSnapshot(trello: try decodeLists(store.lists(shown: true)), dispatcher: try #require(dispatcher(try {
            let f = try tempFolder(); try Data(state.utf8).write(to: f.appendingPathComponent("state.json")); return f
        }())()), t3: nil, comments: ["CF-1": try decodeComments(store.comments("CF-1"))], now: noon)
        for task in expected.tasks {
            let got = try #require(card(snapshot, task.id), "\(task.id) is missing")
            #expect(got["running"] as? Bool == task.running, "\(task.id)")
            #expect(got["stuck"] as? String == task.stuck, "\(task.id)")
        }
        #expect(card(snapshot, "CF-2")?["running"] as? Bool == true)
        #expect(card(snapshot, "CF-2")?["stuck"] is NSNull)
        #expect(card(snapshot, "CF-3")?["running"] as? Bool == false)
        #expect(card(snapshot, "CF-3")?["stuck"] as? String == "Blocked 2 times")
        #expect(card(snapshot, "CF-4")?["stuck"] as? String == "Depends on a card that was not found")
    }

    @Test("S4 without a token the listener answers 401; the socket serves the same route") func noToken() throws {
        let agent = try Running(withState: true)
        defer { agent.stop() }
        #expect(try tcp(agent.port, raw("GET", "/remote/snapshot")).0 == 401)
        #expect(try tcp(agent.port, raw("GET", "/remote/snapshot", headers: ["Authorization": "Bearer \(agent.token)x"])).0 == 401)
        #expect(try unix(agent.socket, raw("GET", "/remote/snapshot")).0 == 200)
    }

    @Test("S6 newer comments do not hide the question: as many are read as the Mac reads") func manyComments() throws {
        let store = try filled()
        for n in 0..<60 { try store.comment("CF-1", "Dispatcher | note \(n): CI still running.", by: .dispatcher, at: noon.addingTimeInterval(-9 * 60 + Double(n))) }
        let agent = try Running(withState: true, store: store)
        defer { agent.stop() }
        let snapshot = try object(tcp(agent.port, raw("GET", "/remote/snapshot", headers: ["Authorization": "Bearer \(agent.token)"])).1)
        let d = try #require((snapshot["decisions"] as? [[String: Any]])?.first)
        #expect((d["question"] as? String)?.contains("Stripe or Adyen") == true)
        #expect(d["answerWindow"] is [String: Any])
    }

    @Test("S7 once the user has answered, no reply is offered, like on the Mac") func answered() throws {
        func options(_ store: Store) throws -> (actions: [String], window: Any?) {
            let agent = try Running(withState: true, store: store)
            defer { agent.stop() }
            let snapshot = try object(tcp(agent.port, raw("GET", "/remote/snapshot", headers: ["Authorization": "Bearer \(agent.token)"])).1)
            let d = try #require((snapshot["decisions"] as? [[String: Any]])?.first)
            return (((d["options"] as? [[String: Any]]) ?? []).compactMap { $0["action"] as? String }, d["answerWindow"])
        }
        let ask = "Verifier run failed: the run timed out."
        let open = try options(try filled(ask: ask))
        #expect(open.actions.contains("reply")) // the setup offers a reply while the question is open
        let store = try filled(ask: ask)
        try store.comment("CF-1", "Try again.", by: .user, at: noon.addingTimeInterval(-5 * 60))
        let after = try options(store)
        #expect(!after.actions.contains("reply"))
        #expect(after.window is NSNull)
    }

    @Test("S3 iPad snapshot leaves Split out") func operatorSplit() throws {
        // CF-643: nothing of the Operator's reaches the paired iPad: not its Split, not its recommendation, not its replies.
        let ask = """
        Operator escalated: Charge the new export by page or by file?
        Why it is yours: product
        Evidence:
        - Sources/Export/Exporter.swift:40 writes one file per order.
        Recommendation: Charge by file; pages vary too much between customers.
        Options:
        1. Charge by file
        2. Charge by page
        Split: Ship export without billing first, then a card for billing.
        """
        let agent = try Running(withState: true, store: try filled(ask: ask))
        defer { agent.stop() }
        let snapshot = try object(tcp(agent.port, raw("GET", "/remote/snapshot", headers: ["Authorization": "Bearer \(agent.token)"])).1)
        #expect(snapshot["dispatcher"] as? String == "ok")
        #expect((snapshot["decisions"] as? [Any])?.isEmpty == true)
        let body = String(decoding: try JSONSerialization.data(withJSONObject: snapshot), as: UTF8.self)
        for text in ["Charge by file", "Charge by page", "billing first", "Split into cards"] { #expect(!body.contains(text), "\(text)") }
        // The card itself stays on the board.
        #expect(card(snapshot, "CF-1") != nil)
    }

    @Test("S3 iPad snapshot leaves an Operator question out while its pull request is being checked") func operatorWhileChecked() throws {
        // CF-643 F1: a question with a builder and a PR is first shown as "being checked", rebuilt from the decision.
        // That stand-in must not carry an Operator decision to the iPad either.
        let ask = """
        Operator escalated: Charge the new export by page or by file?
        Why it is yours: product
        Evidence:
        - Sources/Export/Exporter.swift:40 writes one file per order.
        Recommendation: Charge by file; pages vary too much between customers.
        Options:
        1. Charge by file
        2. Charge by page
        """
        let checking = """
        {"cards":{
          "CF-1":{"shortLink":"Aaaa1111","repo":"acme/shop","phase":"asking","phaseAt":\(ms(2)),"askAt":\(ms(2)),"pr":"https://github.com/acme/shop/pull/7","builder":"thread-a","resume":{"to":"building"}}
        }}
        """
        let store = try Store(path: ":memory:")
        _ = try store.importBoard(Data(board.utf8), actions: Data("[]".utf8))
        try store.comment("CF-1", "Dispatcher | Sergio ask: \(ask)\nReply with a comment on this card; I pass it on and resume.", by: .dispatcher, at: noon.addingTimeInterval(-2 * 60))
        let agent = try Running(withState: true, store: store, stateJSON: checking)
        defer { agent.stop() }
        let snapshot = try object(tcp(agent.port, raw("GET", "/remote/snapshot", headers: ["Authorization": "Bearer \(agent.token)"])).1)
        #expect(snapshot["dispatcher"] as? String == "ok")
        #expect((snapshot["decisions"] as? [Any])?.isEmpty == true)
        #expect(card(snapshot, "CF-1") != nil)

        // The same setup with a builder's question still shows its stand-in, so the test reaches the path it guards.
        let other = try Store(path: ":memory:")
        _ = try other.importBoard(Data(board.utf8), actions: Data("[]".utf8))
        try other.comment("CF-1", "Dispatcher | Sergio ask: \(question)\nReply with a comment on this card; I pass it on and resume.", by: .dispatcher, at: noon.addingTimeInterval(-2 * 60))
        let control = try Running(withState: true, store: other, stateJSON: checking)
        defer { control.stop() }
        let shown = try object(tcp(control.port, raw("GET", "/remote/snapshot", headers: ["Authorization": "Bearer \(control.token)"])).1)
        let stand = (shown["decisions"] as? [[String: Any]])?.first
        #expect(stand?["card"] as? String == "CF-1")
    }

    @Test("S5 the fixture file is the route's output for the test board") func fixtureMatches() throws {
        let agent = try Running(withState: true)
        defer { agent.stop() }
        let body = try tcp(agent.port, raw("GET", "/remote/snapshot", headers: ["Authorization": "Bearer \(agent.token)"])).1
        let shared = try Data(contentsOf: fixture)
        #expect(try object(body) as NSDictionary == object(shared) as NSDictionary,
                "Tests/CherryStoreTests/Fixtures/remote-snapshot.json is out of date. The route now gives:\n\(String(decoding: body, as: UTF8.self))")
    }
}
