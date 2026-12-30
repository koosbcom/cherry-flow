import Foundation
import Testing
import CherryCore
@testable import CherryStore
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

// CF-647: nothing of the Operator's reaches a paired iPad. The ask is the one the kit's dispatcher records in
// kits/native-agents/e2e.test.mjs (S3). Every sample is invented.

private let noon = Date(timeIntervalSince1970: 1_796_731_200)
private func tid(_ minutesAgo: Double, _ tail: String) -> String { String(format: "%08x", Int(noon.timeIntervalSince1970 - minutesAgo * 60)) + tail }
private func ms(_ minutesAgo: Double) -> Int { Int((noon.timeIntervalSince1970 - minutesAgo * 60) * 1000) }

private let packageRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
private let operatorFixtures = packageRoot.appendingPathComponent("Tests/CherryCoreTests/Fixtures/operator")

/// Short, so the socket path stays under the 104 bytes a Unix socket allows.
private func tempFolder() throws -> URL {
    let dir = URL(fileURLWithPath: "/tmp").appendingPathComponent("cf-op-\(UUID().uuidString.prefix(8))")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

// CF-1 waits in Needs Sergio for the Operator's escalation; CF-2 is building.
private let board = """
{"id":"b1","lists":[{"id":"l-build","name":"Building","pos":1},{"id":"l-need","name":"Needs Sergio","pos":2}],
 "cards":[{"id":"\(tid(120, "aaaaaaaaaaaaaaaa"))","shortLink":"Aaaa1111","name":"[Garden Office] Export","desc":"Repo: example/garden","idList":"l-need","pos":1},
          {"id":"\(tid(90, "bbbbbbbbbbbbbbbb"))","shortLink":"Bbbb2222","name":"[Garden Office] Retry helper","desc":"Repo: example/garden","idList":"l-build","pos":1}]}
"""

private let state = """
{"cards":{
  "CF-1":{"shortLink":"Aaaa1111","repo":"example/garden","business":"Garden Office","phase":"asking","phaseAt":\(ms(10)),"askAt":\(ms(10)),"builder":"cf-builder","resume":{"to":"building"}},
  "CF-2":{"shortLink":"Bbbb2222","repo":"example/garden","business":"Garden Office","phase":"building","phaseAt":\(ms(20)),"builder":"cf-other"}
}}
"""

/// The dispatcher's recorded S3 ask on CF-1, posted as the dispatcher posts it.
private func filled(ask: String) throws -> Store {
    let s = try Store(path: ":memory:")
    _ = try s.importBoard(Data(board.utf8), actions: Data("[]".utf8))
    try s.comment("CF-1", "Dispatcher | Sergio ask: \(ask)\nReply with a comment on this card; I pass it on and resume.", by: .dispatcher, at: noon.addingTimeInterval(-10 * 60))
    return s
}

private func recordedAsk() throws -> String {
    String(decoding: try Data(contentsOf: operatorFixtures.appendingPathComponent("dispatcher-s3-ask.txt")), as: UTF8.self)
        .trimmingCharacters(in: .newlines)
}

/// An in-process agent with the loopback listener, serving on its own thread until stopped. Its support folder holds
/// the dispatcher's state and an Operator runs file, so a route that served the runs would have something to show.
private final class Running: @unchecked Sendable {
    let server: AgentServer
    let token: String
    private let lock = NSLock()
    private var stopped = false, done = false

    init(store: Store) throws {
        let folder = try tempFolder()
        try Data(state.utf8).write(to: folder.appendingPathComponent("state.json"))
        let runs = folder.appendingPathComponent("operator")
        try FileManager.default.createDirectory(at: runs, withIntermediateDirectories: true)
        try Data(contentsOf: operatorFixtures.appendingPathComponent("dispatcher-s3-runs.jsonl")).write(to: runs.appendingPathComponent("runs.jsonl"))
        let devices = Devices(folder: folder)
        token = try devices.add(name: "Test iPad")
        let dispatcher: () -> DispatcherData? = {
            guard let data = try? Data(contentsOf: folder.appendingPathComponent("state.json")),
                  let cards = try? loadState(data), let readiness = try? loadReadiness(data) else { return nil }
            return DispatcherData(cards: cards, readiness: readiness)
        }
        server = try AgentServer(socket: folder.appendingPathComponent("a.sock").path,
                                 router: Router(store: store, dispatcher: dispatcher, devices: devices, support: folder, now: { noon }), remotePort: 0)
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

private func raw(_ method: String, _ target: String, token: String, body: Data = Data()) -> Data {
    var head = "\(method) \(target) HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer \(token)\r\n"
    if !body.isEmpty { head += "Content-Type: application/json\r\n" }
    return Data((head + "Content-Length: \(body.count)\r\n\r\n").utf8) + body
}

private func tcp(_ port: Int, _ bytes: Data) throws -> (Int, String) {
    let fd = socket(AF_INET, streamType, 0)
    guard fd >= 0 else { throw POSIXError(.EIO) }
    defer { _ = sysClose(fd) }
    var addr = sockaddr_in()
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = in_port_t(UInt16(port).bigEndian)
    addr.sin_addr.s_addr = UInt32(0x7f00_0001).bigEndian
    let ok = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
    guard ok == 0 else { throw POSIXError(.ECONNREFUSED) }
    var limit = timeval(tv_sec: 10, tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
    _ = bytes.withUnsafeBytes { send(fd, $0.baseAddress, $0.count, 0) }
    var out = Data(), chunk = [UInt8](repeating: 0, count: 4096)
    while true { let n = recv(fd, &chunk, chunk.count, 0); if n <= 0 { break }; out.append(contentsOf: chunk[0..<n]) }
    let split = try #require(out.range(of: Data("\r\n\r\n".utf8)))
    let status = String(decoding: out[..<split.lowerBound], as: UTF8.self).split(separator: " ").dropFirst().first.flatMap { Int($0) } ?? 0
    return (status, String(decoding: out[split.upperBound...], as: UTF8.self))
}

@Suite(.serialized, .ownThreads) struct OperatorRemoteTests {
    @Test("a paired iPad token does not reach operator/runs") func runsClosed() throws {
        let agent = try Running(store: try filled(ask: try recordedAsk()))
        defer { agent.stop() }
        // The token works: the same connection reads the snapshot.
        #expect(try tcp(agent.port, raw("GET", "/remote/snapshot", token: agent.token)).0 == 200)
        for target in ["/operator/runs", "/operator", "/remote/operator/runs", "/remote/operator", "/remote/operator/runs.jsonl"] {
            let (status, body) = try tcp(agent.port, raw("GET", target, token: agent.token))
            #expect(status != 200, "\(target)")
            #expect(!body.contains("op-CF-9102") && !body.contains("Charge by file"), "\(target)")
        }
        // Nor can it post a 'Change this' override.
        let (status, _) = try tcp(agent.port, raw("POST", "/operator/change", token: agent.token, body: Data(#"{"card":"CF-2","text":"x"}"#.utf8)))
        #expect(status != 200)
        #expect(!RemoteListener.allowed(HTTPRequest(method: "GET", path: "/operator/runs", headers: [:])))
    }

    @Test("remote/snapshot has no Split and no Operator decision") func snapshotWithoutSplit() throws {
        let ask = try recordedAsk()
        #expect(ask.contains("\nSplit: "))
        let agent = try Running(store: try filled(ask: ask))
        defer { agent.stop() }
        let (status, body) = try tcp(agent.port, raw("GET", "/remote/snapshot", token: agent.token))
        #expect(status == 200)
        let snapshot = try #require(try JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any])
        #expect(snapshot["dispatcher"] as? String == "ok")
        #expect((snapshot["decisions"] as? [Any])?.isEmpty == true)
        for hidden in ["Split", "billing first", "Charge by file", "Charge by page", "openChat", "Operator"] {
            #expect(!body.contains(hidden), "\(hidden)")
        }
        // The card itself stays on the iPad's board.
        let cards = ((snapshot["columns"] as? [[String: Any]]) ?? []).flatMap { ($0["cards"] as? [[String: Any]]) ?? [] }
        #expect(cards.contains { $0["id"] as? String == "CF-1" })
    }
}
