import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
import CherryCore
@testable import CherryStore
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

// CherryAgent's loopback listener for `tailscale serve` (CF-206, spec: specs/step-3b-agent.md). Every sample is invented.

private let noon = Date(timeIntervalSince1970: 1_796_731_200)
private func tid(_ minutesAgo: Double, _ tail: String) -> String { String(format: "%08x", Int(noon.timeIntervalSince1970 - minutesAgo * 60)) + tail }

/// Short, so the socket path stays under the 104 bytes a Unix socket allows.
private func tempFolder() throws -> URL {
    let dir = URL(fileURLWithPath: "/tmp").appendingPathComponent("cf-rl-\(UUID().uuidString.prefix(8))")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

private let board = """
{"id":"b1","lists":[{"id":"l-todo","name":"To Do","pos":1},{"id":"l-ready","name":"Ready","pos":2},{"id":"l-need","name":"Needs Sergio","pos":5},{"id":"l-disc","name":"Discarded","pos":8}],
 "cards":[{"id":"\(tid(90, "aaaaaaaaaaaaaaaa"))","shortLink":"Aaaa1111","name":"[Shop] One","desc":"Repo: acme/shop","idList":"l-need","pos":1},
          {"id":"\(tid(60, "bbbbbbbbbbbbbbbb"))","shortLink":"Bbbb2222","name":"[Shop] Two","desc":"Repo: acme/shop","idList":"l-todo","pos":2}]}
"""
private func filled(_ path: String = ":memory:") throws -> Store {
    let s = try Store(path: path)
    _ = try s.importBoard(Data(board.utf8), actions: Data("[]".utf8))
    return s
}

/// A raw HTTP request: the head lines, then the body.
private func raw(_ method: String, _ target: String, headers: [String: String] = [:], body: Data = Data()) -> Data {
    var head = "\(method) \(target) HTTP/1.1\r\nHost: 127.0.0.1\r\n"
    for (k, v) in headers.sorted(by: { $0.key < $1.key }) { head += "\(k): \(v)\r\n" }
    head += "Content-Length: \(body.count)\r\n\r\n"
    return Data(head.utf8) + body
}

/// The same bytes the app's request would put on the wire, with the headers changed as given.
private func raw(_ r: URLRequest, headers extra: [String: String]) throws -> Data {
    let x = try #require(agentRoute(r))
    var headers = x.headers
    for (k, v) in extra { headers[k] = v }
    return raw(x.method, x.target, headers: headers, body: x.body)
}

/// Sends the bytes to 127.0.0.1:port and returns the status and the body.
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
    return try exchange(fd, bytes)
}

private func unix(_ path: String, _ bytes: Data) throws -> (Int, String) {
    let fd = socket(AF_UNIX, streamType, 0)
    guard fd >= 0 else { throw POSIXError(.EIO) }
    defer { _ = sysClose(fd) }
    var addr = AgentServer.address(path)
    let ok = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
    guard ok == 0 else { throw POSIXError(.ECONNREFUSED) }
    return try exchange(fd, bytes)
}

private func exchange(_ fd: Int32, _ bytes: Data) throws -> (Int, String) {
    var limit = timeval(tv_sec: 10, tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
    _ = bytes.withUnsafeBytes { send(fd, $0.baseAddress, $0.count, 0) }
    var out = Data(), chunk = [UInt8](repeating: 0, count: 4096)
    while true { let n = recv(fd, &chunk, chunk.count, 0); if n <= 0 { break }; out.append(contentsOf: chunk[0..<n]) }
    let text = String(decoding: out, as: UTF8.self)
    let status = text.split(separator: " ").dropFirst().first.flatMap { Int($0) } ?? 0
    let body = text.range(of: "\r\n\r\n").map { String(text[$0.upperBound...]) } ?? ""
    return (status, body)
}

/// What a child process printed, collected as it arrives.
private final class Output: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    func append(_ d: Data) { lock.lock(); data.append(d); lock.unlock() }
    var text: String { lock.lock(); defer { lock.unlock() }; return String(decoding: data, as: UTF8.self) }
}

/// Serves until stopped, on a thread of its own, keeping the lines the server logged.
private final class Running: @unchecked Sendable {
    let server: AgentServer
    private let output = Output(), lock = NSLock()
    private var stopped = false, done = false
    init(_ make: (@escaping @Sendable (String) -> Void) throws -> AgentServer) throws {
        let output = output
        server = try make { output.append(Data(($0 + "\n").utf8)) }
        Thread { [self] in
            while !self.isStopped { self.server.serveOne(waitingAtMost: 50) }
            self.lock.lock(); self.done = true; self.lock.unlock()
        }.start()
    }
    private var isStopped: Bool { lock.lock(); defer { lock.unlock() }; return stopped }
    var log: [String] { output.text.split(separator: "\n").map(String.init) }
    func stop() {
        lock.lock(); stopped = true; lock.unlock()
        while true { lock.lock(); let d = done; lock.unlock(); if d { break }; usleep(10_000) }
        server.close()
    }
}

// MARK: the binary

/// Where SwiftPM put `cherry-agent`: next to the test bundle.
private func agentBinary() throws -> URL {
    var places: [URL] = Bundle.allBundles.map(\.bundleURL).filter { $0.pathExtension == "xctest" }.map { $0.deletingLastPathComponent() }
    places.append(URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent())
    places.append(URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(".build/debug"))
    let found = places.map { $0.appendingPathComponent("cherry-agent") }.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    return try #require(found, "cherry-agent is not built; run swift build first")
}

/// Runs `cherry-agent` with HOME set to the folder, so it never sees the real support folder.
private func run(_ home: URL, _ args: [String]) throws -> (Int32, String) {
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

/// A `cherry-agent serve --remote-port 0` that keeps running until stopped.
private final class Served {
    let process = Process(), output = Output()
    private let pipe = Pipe(), exited = DispatchSemaphore(value: 0)
    private var started = false
    var port = 0

    init(home: URL, db: String) throws {
        process.executableURL = try agentBinary()
        process.arguments = ["serve", "--db", db, "--socket", home.appendingPathComponent("s/agent.sock").path,
                             "--dispatcher", home.appendingPathComponent("no-dispatcher").path, "--remote-port", "0"]
        process.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin"]
        process.standardOutput = pipe
        process.standardError = pipe
        let output = output
        pipe.fileHandleForReading.readabilityHandler = { handle in
            let d = handle.availableData
            if d.isEmpty { handle.readabilityHandler = nil } else { output.append(d) }
        }
        let exited = exited
        process.terminationHandler = { _ in exited.signal() }
        try process.run()
        started = true
        let deadline = Date().addingTimeInterval(30)
        let prefix = "CherryAgent remote on 127.0.0.1:"
        while Date() < deadline, process.isRunning {
            if let line = output.text.split(separator: "\n").first(where: { $0.hasPrefix(prefix) }), let n = Int(line.dropFirst(prefix.count)) { port = n; break }
            usleep(20_000)
        }
    }

    /// Stops cherry-agent with SIGTERM, falling back to SIGKILL after 5 s. Returns true when SIGTERM alone stopped it.
    @discardableResult func stop() -> Bool {
        pipe.fileHandleForReading.readabilityHandler = nil
        guard started else { return true }
        started = false
        if process.isRunning { process.terminate() }
        if exited.wait(timeout: .now() + .seconds(5)) == .success { return true }
        if process.processIdentifier > 0 {
            kill(process.processIdentifier, SIGKILL)
            _ = exited.wait(timeout: .now() + .seconds(2))
        }
        return false
    }
}

private func bearer(_ token: String) -> [String: String] { ["Authorization": "Bearer \(token)"] }

@Suite(.serialized) struct RemoteListenerTests {
    @Test("R1 the binary prints its loopback port and that port answers; in process remotePort is set") func port() throws {
        let home = try tempFolder()
        let served = try Served(home: home, db: home.appendingPathComponent("cards.sqlite").path)
        defer { served.stop() }
        #expect(served.port > 0, "printed: \(served.output.text)")
        #expect(try tcp(served.port, raw("GET", "/health")).0 == 401) // it answers, and wants a token

        let folder = try tempFolder()
        let server = try AgentServer(socket: folder.appendingPathComponent("a.sock").path,
                                     router: Router(store: try filled(), dispatcher: { nil }, devices: Devices(folder: folder)), remotePort: 0)
        defer { server.close() }
        #expect((server.remotePort ?? 0) > 0)
        #expect(served.stop(), "cherry-agent did not exit on SIGTERM")
    }

    @Test("R2 a device added by the CLI counts at once, no token is 401, a removed device is 401") func liveDevices() throws {
        let home = try tempFolder()
        let served = try Served(home: home, db: home.appendingPathComponent("cards.sqlite").path)
        defer { served.stop() }
        try #require(served.port > 0, "printed: \(served.output.text)")
        let (status, printed) = try run(home, ["device", "add", "t"])
        #expect(status == 0)
        let token = try #require(printed.split(separator: "\n").last.map(String.init))
        #expect(try tcp(served.port, raw("GET", "/health", headers: bearer(token))).0 == 200)
        #expect(try tcp(served.port, raw("GET", "/health")).0 == 401)
        #expect(try tcp(served.port, raw("GET", "/health", headers: bearer(token + "x"))).0 == 401)
        #expect(try run(home, ["device", "remove", "t"]).0 == 0)
        #expect(try tcp(served.port, raw("GET", "/health", headers: bearer(token))).0 == 401)
        usleep(200_000) // the log lines are printed before the replies; give the pipe a moment
        let log = served.output.text
        #expect(log.contains("remote t GET /health 200") && log.contains("remote - GET /health 401"))
        #expect(!log.contains(token) && !log.lowercased().contains("bearer"))
    }

    @Test("R3 the app's move and comment, sent as the dispatcher with a token, land as the user") func writesAsUser() throws {
        let home = try tempFolder(), db = home.appendingPathComponent("cards.sqlite").path
        let before = try filled(db).changes(since: .distantPast).count
        let served = try Served(home: home, db: db)
        defer { served.stop() }
        try #require(served.port > 0, "printed: \(served.output.text)")
        let token = try Devices(folder: home.appendingPathComponent("Library/Application Support/Cherry Flow")).add(name: "Test iPad")
        var headers = bearer(token)
        headers["X-Cherry-Author"] = "dispatcher"
        let w = CherryWriter()
        #expect(try tcp(served.port, raw(w.move(card: "CF-1", toList: "l-ready"), headers: headers)).0 == 200)
        #expect(try tcp(served.port, raw(w.comment(card: "CF-1", text: "from the iPad"), headers: headers)).0 == 200)
        let (_, card) = try tcp(served.port, raw("GET", "/1/cards/CF-1", headers: bearer(token)))
        let list = (try JSONSerialization.jsonObject(with: Data(card.utf8)) as? [String: Any])?["list"] as? [String: Any]
        #expect(list?["name"] as? String == "Ready")
        let rows = try Store(path: db).changes(since: .distantPast).dropFirst(before)
        #expect(rows.map(\.kind) == ["move", "comment"] && rows.allSatisfy { $0.author == "user" })
    }

    @Test("R4 authorize sets author and device itself; the socket drops a client's device header") func authorize() throws {
        let folder = try tempFolder(), devices = Devices(folder: folder)
        let token = try devices.add(name: "Test iPad")
        let sent = HTTPRequest(method: "GET", path: "/health", headers: ["authorization": "Bearer \(token)", "x-cherry-device": "other", "x-cherry-author": "dispatcher"])
        let r = try #require(RemoteListener.authorize(sent, devices: devices))
        #expect(r.headers["x-cherry-device"] == "Test iPad" && r.headers["x-cherry-author"] == "user")
        #expect(RemoteListener.authorize(HTTPRequest(method: "GET", path: "/health", headers: ["x-cherry-device": "other"]), devices: devices) == nil)
        #expect(RemoteListener.authorize(HTTPRequest(method: "GET", path: "/health", headers: ["authorization": "Bearer nope"]), devices: devices) == nil)
        #expect(RemoteListener.authorize(HTTPRequest(method: "GET", path: "/health", headers: ["authorization": token]), devices: devices) == nil)

        let path = folder.appendingPathComponent("a.sock").path
        let server = try AgentServer(socket: path, router: Router(store: try filled(), dispatcher: { nil }, devices: devices))
        let seen = Output()
        server.onRequest = { r in seen.append(Data("\(r.headers["x-cherry-device"] ?? "none")|\(r.headers["x-cherry-author"] ?? "none")\n".utf8)) }
        let running = try Running { _ in server }
        defer { running.stop() }
        #expect(try unix(path, raw("GET", "/health", headers: ["X-Cherry-Device": "other", "X-Cherry-Author": "user"])).0 == 200)
        #expect(seen.text == "none|user\n")
    }

    @Test("R5 the listener refuses desc and agent routes; the socket still takes them") func allowList() throws {
        let folder = try tempFolder(), devices = Devices(folder: folder), store = try filled()
        let before = try store.changes(since: .distantPast).count
        let token = try devices.add(name: "Test iPad")
        let path = folder.appendingPathComponent("a.sock").path
        let running = try Running { log in try AgentServer(socket: path, router: Router(store: store, dispatcher: { nil }, devices: devices), remotePort: 0, log: log) }
        defer { running.stop() }
        let port = try #require(running.server.remotePort)
        let form = ["Content-Type": "application/x-www-form-urlencoded"]
        func with(_ a: [String: String], _ b: [String: String]) -> [String: String] { a.merging(b) { $1 } }
        let desc = Data("desc=changed".utf8)
        #expect(try tcp(port, raw("PUT", "/1/cards/CF-1", headers: with(bearer(token), form), body: desc)).0 == 403)
        #expect(try tcp(port, raw("PUT", "/1/cards/CF-1?idList=l-ready&desc=changed", headers: bearer(token))).0 == 403)
        #expect(try tcp(port, raw("PUT", "/1/cards/CF-1?idList=l-ready&pos=top&name=x", headers: bearer(token))).0 == 403)
        let lists = try JSONSerialization.jsonObject(with: store.lists(shown: false)) as? [[String: Any]] ?? []
        let one = lists.flatMap { ($0["cards"] as? [[String: Any]]) ?? [] }.first { $0["id"] as? String == "CF-1" }
        #expect(one?["desc"] as? String == "Repo: acme/shop" && one?["idList"] as? String == "l-need")
        #expect(try store.changes(since: .distantPast).count == before)
        let discard = Data(#"{"cards":["CF-2"]}"#.utf8), json = ["Content-Type": "application/json"]
        let device = Data(#"{"name":"Other iPad"}"#.utf8)
        for (target, body) in [("/agent/discard", discard), ("/agent/devices", device), ("//agent/discard", discard), ("/%61gent/devices", device)] {
            #expect(try tcp(port, raw("POST", target, headers: with(bearer(token), json), body: body)).0 == 403, "\(target)")
        }
        #expect(try tcp(port, raw("GET", "/agent/devices", headers: bearer(token))).0 == 403)
        #expect(try tcp(port, raw("GET", "/changes?since=2026-01-01T00:00:00Z", headers: bearer(token))).0 == 403)
        #expect(try tcp(port, raw("POST", "/1/cards?idList=l-todo&name=x", headers: bearer(token))).0 == 403)
        #expect(try devices.list().map(\.name) == ["Test iPad"])
        #expect(try tcp(port, raw("GET", "/remote/later", headers: bearer(token))).0 == 404) // allowed, not built yet
        #expect(try tcp(port, raw("GET", "/1/boards/b1/lists", headers: bearer(token))).0 == 200)
        #expect(try tcp(port, raw("GET", "/1/cards/CF-1/actions", headers: bearer(token))).0 == 200)

        let author = ["X-Cherry-Author": "user"]
        #expect(try unix(path, raw("PUT", "/1/cards/CF-1", headers: with(author, form), body: desc)).0 == 200)
        #expect(try unix(path, raw("POST", "/agent/discard", headers: with(author, json), body: discard)).0 == 200)
        #expect(try unix(path, raw("POST", "/agent/devices", headers: json, body: device)).0 == 200)
        #expect(running.log.contains("remote Test iPad PUT /1/cards/CF-1 403"))
        #expect(!running.log.joined().contains(token))
    }

    @Test("R7 chunked bodies are read whole, so desc is still refused; a mixed-case form type reads the same fields") func framing() throws {
        let folder = try tempFolder(), devices = Devices(folder: folder), store = try filled()
        let before = try store.changes(since: .distantPast).count
        let token = try devices.add(name: "Test iPad")
        let running = try Running { log in try AgentServer(socket: folder.appendingPathComponent("a.sock").path, router: Router(store: store, dispatcher: { nil }, devices: devices), remotePort: 0, log: log) }
        defer { running.stop() }
        let port = try #require(running.server.remotePort)
        func chunked(_ text: String) -> Data {
            let mid = text.index(text.startIndex, offsetBy: text.count / 2)
            let parts = [String(text[..<mid]), String(text[mid...])]
            return Data((parts.map { String($0.utf8.count, radix: 16) + "\r\n" + $0 + "\r\n" }.joined() + "0\r\n\r\n").utf8)
        }
        func head(_ method: String, _ target: String, _ headers: [String: String]) -> Data {
            Data(("\(method) \(target) HTTP/1.1\r\nHost: 127.0.0.1\r\n" + headers.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value)\r\n" }.joined() + "\r\n").utf8)
        }
        let form = ["Authorization": "Bearer \(token)", "Content-Type": "application/x-www-form-urlencoded", "Transfer-Encoding": "chunked"]
        #expect(try tcp(port, head("PUT", "/1/cards/CF-1", form) + chunked("desc=changed&idList=l-ready")).0 == 403)
        #expect(try tcp(port, head("PUT", "/1/cards/CF-1", form) + chunked("desc=changed")).0 == 403)
        #expect(try store.changes(since: .distantPast).count == before)
        var both = form; both["Content-Length"] = "5"
        #expect(try tcp(port, head("PUT", "/1/cards/CF-1", both) + chunked("desc=changed")).0 == 400)
        #expect(try store.changes(since: .distantPast).count == before)
        let mixed = ["Authorization": "Bearer \(token)", "Content-Type": "Application/X-WWW-Form-Urlencoded; charset=UTF-8"]
        #expect(try tcp(port, raw("PUT", "/1/cards/CF-1", headers: mixed, body: Data("desc=changed".utf8))).0 == 403)
        #expect(try tcp(port, raw("PUT", "/1/cards/CF-1", headers: mixed, body: Data("idList=l-ready&pos=top".utf8))).0 == 200)
        #expect(try tcp(port, head("PUT", "/1/cards/CF-2", form) + chunked("idList=l-ready&pos=top")).0 == 200)
        let moved = try store.changes(since: .distantPast).dropFirst(before)
        #expect(moved.map(\.kind) == ["move", "move"] && moved.map(\.card) == ["CF-1", "CF-2"] && moved.allSatisfy { $0.author == "user" })
    }

    @Test("R8 a negative Content-Length is a 400, and the agent keeps serving both listeners") func badLength() throws {
        let folder = try tempFolder(), devices = Devices(folder: folder), path = folder.appendingPathComponent("a.sock").path
        let token = try devices.add(name: "Test iPad")
        let running = try Running { log in try AgentServer(socket: path, router: Router(store: try filled(), dispatcher: { nil }, devices: devices), remotePort: 0, log: log) }
        defer { running.stop() }
        let port = try #require(running.server.remotePort)
        let bad = Data("PUT /1/cards/CF-1 HTTP/1.1\r\nContent-Length: -5\r\nContent-Type: application/x-www-form-urlencoded\r\n\r\ndesc=x".utf8)
        #expect(try tcp(port, bad).0 == 400)
        #expect(try unix(path, bad).0 == 400)
        #expect(try tcp(port, Data("GET /health HTTP/1.1\r\nContent-Length: nope\r\n\r\n".utf8)).0 == 400)
        #expect(try tcp(port, raw("GET", "/health", headers: bearer(token))).0 == 200)
        #expect(try unix(path, raw("GET", "/health")).0 == 200)
    }

    @Test("R9 a TCP client that trickles bytes cannot hold up the socket past the time limit") func slowClient() throws {
        let folder = try tempFolder(), devices = Devices(folder: folder), path = folder.appendingPathComponent("a.sock").path
        let running = try Running { log in
            let s = try AgentServer(socket: path, router: Router(store: try filled(), dispatcher: { nil }, devices: devices), remotePort: 0, log: log)
            s.ioLimit = 1
            return s
        }
        defer { running.stop() }
        let port = try #require(running.server.remotePort)
        let slow = socket(AF_INET, streamType, 0)
        let stop = Output(), exited = DispatchSemaphore(value: 0)
        defer {
            // Stop the trickle before its socket closes, so it never sends on a closed or reused descriptor.
            stop.append(Data([1]))
            exited.wait()
            _ = sysClose(slow)
        }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(UInt16(port).bigEndian)
        addr.sin_addr.s_addr = UInt32(0x7f00_0001).bigEndian
        let ok = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(slow, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        try #require(ok == 0)
        let trickle = Thread {
            // One byte every 200 ms for 6 s: each read alone is quick, so only a limit on the whole request stops it.
            for _ in 0..<30 where stop.text.isEmpty { var b: UInt8 = 88; if send(slow, &b, 1, 0) <= 0 { break }; usleep(200_000) }
            exited.signal()
        }
        let start = Array("GET /health HTTP/1.1\r\nX-Slow: ".utf8)
        _ = start.withUnsafeBytes { send(slow, $0.baseAddress, $0.count, 0) }
        trickle.start()
        usleep(300_000) // the server has taken the slow connection by now
        let started = Date()
        #expect(try unix(path, raw("GET", "/health")).0 == 200)
        #expect(Date().timeIntervalSince(started) < 3, "the socket waited \(Date().timeIntervalSince(started)) s")
    }

    @Test("R10 authorize reads and replaces headers whatever their case") func headerCase() throws {
        let devices = Devices(folder: try tempFolder())
        let token = try devices.add(name: "Test iPad")
        let sent = HTTPRequest(method: "GET", path: "/health", headers: ["Authorization": "bearer \(token)", "X-Cherry-Device": "other", "X-CHERRY-AUTHOR": "dispatcher"])
        let r = try #require(RemoteListener.authorize(sent, devices: devices))
        #expect(r.headers == ["x-cherry-device": "Test iPad", "x-cherry-author": "user"])
        let lower = HTTPRequest(method: "GET", path: "/health", headers: ["authorization": "Bearer \(token)", "X-Cherry-Device": "other", "x-Cherry-Author": "dispatcher"])
        #expect(try #require(RemoteListener.authorize(lower, devices: devices)).headers == ["x-cherry-device": "Test iPad", "x-cherry-author": "user"])
    }

    @Test("R11 routing that outlasts the I/O limit still sends its reply") func slowRouting() throws {
        let folder = try tempFolder(), store = try filled(), path = folder.appendingPathComponent("a.sock").path
        let before = try store.changes(since: .distantPast).count
        let server = try AgentServer(socket: path, router: Router(store: store, dispatcher: { nil }, devices: Devices(folder: folder)))
        server.ioLimit = 1
        server.onRequest = { _ in usleep(1_500_000) }
        let running = try Running { _ in server }
        defer { running.stop() }
        let body = Data("text=slow%20but%20sent".utf8)
        let (status, _) = try unix(path, raw("POST", "/1/cards/CF-1/actions/comments", headers: ["X-Cherry-Author": "user", "Content-Type": "application/x-www-form-urlencoded"], body: body))
        #expect(status == 200)
        let rows = try store.changes(since: .distantPast).dropFirst(before)
        #expect(rows.map(\.kind) == ["comment"] && rows.first?.detail == "slow but sent")
    }

    @Test("R6 without a remote port there is no TCP listener") func off() throws {
        let folder = try tempFolder()
        let server = try AgentServer(socket: folder.appendingPathComponent("a.sock").path, router: Router(store: try filled(), dispatcher: { nil }))
        defer { server.close() }
        #expect(server.remotePort == nil)
    }

    @Test("A paired device's PUT with name gets 403 and the title stays the same") func refusesNameEdit() throws {
        let folder = try tempFolder(), devices = Devices(folder: folder), store = try filled()
        let before = try store.changes(since: .distantPast).count
        let token = try devices.add(name: "Test iPad")
        let path = folder.appendingPathComponent("a.sock").path
        let running = try Running { log in try AgentServer(socket: path, router: Router(store: store, dispatcher: { nil }, devices: devices), remotePort: 0, log: log) }
        defer { running.stop() }
        let port = try #require(running.server.remotePort)
        let w = CherryWriter()
        #expect(try tcp(port, raw(w.edit(card: "CF-1", name: "[Shop] Hijacked"), headers: bearer(token))).0 == 403)
        #expect(try tcp(port, raw(w.edit(card: "CF-1", name: "[Shop] Hijacked", desc: "changed"), headers: bearer(token))).0 == 403)
        #expect(try tcp(port, raw("PUT", "/1/cards/CF-1?name=Hijacked", headers: bearer(token))).0 == 403)
        let card = try JSONSerialization.jsonObject(with: store.card("CF-1")) as? [String: Any]
        #expect(card?["name"] as? String == "[Shop] One")
        #expect(try store.changes(since: .distantPast).count == before)
    }

    // CF-644: the Operator screen reads runs.jsonl on the Mac. No route serves it, under remote/ or anywhere else.
    @Test("paired iPad cannot reach Operator routes") func operatorRoutesClosed() throws {
        let folder = try tempFolder(), devices = Devices(folder: folder)
        let token = try devices.add(name: "Test iPad")
        let path = folder.appendingPathComponent("a.sock").path
        let running = try Running { log in try AgentServer(socket: path, router: Router(store: try filled(), dispatcher: { nil }, devices: devices), remotePort: 0, log: log) }
        defer { running.stop() }
        let port = try #require(running.server.remotePort)
        #expect(try tcp(port, raw("GET", "/operator/runs", headers: bearer(token))).0 == 403)
        #expect(try tcp(port, raw("GET", "/operator", headers: bearer(token))).0 == 403)
        let json = ["Content-Type": "application/json"].merging(bearer(token)) { $1 }
        #expect(try tcp(port, raw("POST", "/operator/change", headers: json, body: Data(#"{"text":"x"}"#.utf8))).0 == 403)
        for target in ["/remote/operator", "/remote/operator/runs"] {
            let (status, body) = try tcp(port, raw("GET", target, headers: bearer(token)))
            #expect(status != 200 && !body.contains("CF-9001"), "\(target)")
        }
        #expect(!RemoteListener.allowed(HTTPRequest(method: "GET", path: "/operator/runs", headers: [:])))
    }
}
