import Foundation
import Testing
import CherryCore
@testable import CherryStore
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

// POST remote/feature-ideas: the iPad sends a feature idea, the agent keeps it in feature-ideas.json (CF-211). Every sample is invented.

private let noon = Date(timeIntervalSince1970: 1_796_731_200)

/// Short, so the socket path stays under the 104 bytes a Unix socket allows. It stands in for the support folder.
private func tempFolder() throws -> URL {
    let dir = URL(fileURLWithPath: "/tmp").appendingPathComponent("cf-ir-\(UUID().uuidString.prefix(8))")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

/// An in-process agent with the loopback listener and a paired `ipad-a`, serving on its own thread until stopped.
private final class Running: @unchecked Sendable {
    let server: AgentServer, socket: String, folder: URL, token: String
    private let lock = NSLock()
    private var stopped = false, done = false

    init() throws {
        folder = try tempFolder()
        let devices = Devices(folder: folder)
        token = try devices.add(name: "ipad-a")
        socket = folder.appendingPathComponent("a.sock").path
        let router = Router(store: try Store(path: ":memory:"), dispatcher: { nil }, devices: devices, support: folder, now: { noon })
        server = try AgentServer(socket: socket, router: router, remotePort: 0)
        Thread { [self] in
            while !self.isStopped { self.server.serveOne(waitingAtMost: 50) }
            self.lock.lock(); self.done = true; self.lock.unlock()
        }.start()
    }
    private var isStopped: Bool { lock.lock(); defer { lock.unlock() }; return stopped }
    var port: Int { server.remotePort ?? 0 }
    var file: URL { folder.appendingPathComponent("feature-ideas.json") }
    func stop() {
        lock.lock(); stopped = true; lock.unlock()
        while true { lock.lock(); let d = done; lock.unlock(); if d { break }; usleep(10_000) }
        server.close()
        try? FileManager.default.removeItem(at: folder)
    }
}

private func post(_ body: [String: Any], headers: [String: String] = [:]) throws -> Data {
    let data = try JSONSerialization.data(withJSONObject: body)
    var head = "POST /remote/feature-ideas HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Type: application/json\r\n"
    for (k, v) in headers.sorted(by: { $0.key < $1.key }) { head += "\(k): \(v)\r\n" }
    return Data((head + "Content-Length: \(data.count)\r\n\r\n").utf8) + data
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
    let split = out.range(of: Data("\r\n\r\n".utf8))
    let head = String(decoding: split.map { out[..<$0.lowerBound] } ?? out, as: UTF8.self)
    let status = head.split(separator: " ").dropFirst().first.flatMap { Int($0) } ?? 0
    return (status, split.map { Data(out[$0.upperBound...]) } ?? Data())
}

private func mode(_ url: URL) throws -> Int {
    try #require((FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue)
}

@Suite(.serialized) struct IdeaRouteTests {
    @Test("CF-211 the idea is kept 0600 under the token's device, whatever device the client claims")
    func keepsIdea() throws {
        let agent = try Running()
        defer { agent.stop() }
        let (status, body) = try tcp(agent.port, post(["project": "Storefront", "title": "Saved carts", "idea": "Keep the cart across devices."],
                                                       headers: ["Authorization": "Bearer \(agent.token)", "X-Cherry-Device": "forged"]))
        #expect(status == 200)
        let id = try #require((try JSONSerialization.jsonObject(with: body) as? [String: Any])?["id"] as? String)
        #expect(try mode(agent.file) == 0o600)
        let box = try loadFeatureIdeas(from: agent.file)
        let idea = try #require(box.ideas.first)
        #expect(box.ideas.count == 1)
        #expect(idea.id == id && idea.device == "ipad-a" && idea.title == "Saved carts" && idea.project == "Storefront")
        #expect(idea.idea == "Keep the cart across devices." && !idea.imported && idea.at == noon)
    }

    @Test("CF-211 a 121-character title or an 8,001-character idea is 400 and the file is unchanged; no token is 401")
    func refusesBadInput() throws {
        let agent = try Running()
        defer { agent.stop() }
        let auth = ["Authorization": "Bearer \(agent.token)"]
        #expect(try tcp(agent.port, post(["title": "First", "idea": "One."], headers: auth)).0 == 200)
        let before = try Data(contentsOf: agent.file)
        #expect(try tcp(agent.port, post(["title": String(repeating: "t", count: 121), "idea": "x"], headers: auth)).0 == 400)
        #expect(try tcp(agent.port, post(["title": "Fine", "idea": String(repeating: "i", count: 8_001)], headers: auth)).0 == 400)
        #expect(try tcp(agent.port, post(["idea": "no title"], headers: auth)).0 == 400)
        // Counted as sent: a trailing space does not bring them under the limits.
        #expect(try tcp(agent.port, post(["title": String(repeating: "t", count: 120) + " ", "idea": "x"], headers: auth)).0 == 400)
        #expect(try tcp(agent.port, post(["title": "Fine", "idea": String(repeating: "i", count: 8_000) + " "], headers: auth)).0 == 400)
        #expect(try tcp(agent.port, post(["title": "Fine", "idea": "x"])).0 == 401)
        #expect(try Data(contentsOf: agent.file) == before)
    }

    @Test("CF-211 over the socket without a device header the idea is the Mac's")
    func socketIsMac() throws {
        let agent = try Running()
        defer { agent.stop() }
        // The socket strips any device a client sends, so this one is dropped too.
        let (status, _) = try unix(agent.socket, post(["title": "Gift notes", "idea": "A note with a gift."], headers: ["X-Cherry-Device": "forged"]))
        #expect(status == 200)
        #expect(try loadFeatureIdeas(from: agent.file).ideas.map(\.device) == ["mac"])
    }
}
