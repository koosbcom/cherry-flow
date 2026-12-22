import Foundation
import Testing
import CherryCore
@testable import CherryStore
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

// Spec: specs/step-3b-agent.md. Every sample is invented.

private let noon = Date(timeIntervalSince1970: 1_796_731_200)
private func tid(_ minutesAgo: Double, _ tail: String) -> String { String(format: "%08x", Int(noon.timeIntervalSince1970 - minutesAgo * 60)) + tail }
private func isoNoon(_ minutesAgo: Double) -> String { let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]; return f.string(from: noon.addingTimeInterval(-minutesAgo * 60)) }

private final class Clock: @unchecked Sendable { var t = noon; func tick() -> Date { t += 1; return t } }
private func filled() throws -> Store {
    let clock = Clock()
    let s = try Store(path: ":memory:", now: clock.tick)
    let board = """
    {"id":"board1","lists":[{"id":"l-todo","name":"To Do","pos":1},{"id":"l-need","name":"Needs Sergio","pos":2},{"id":"l-back","name":"Backlog","pos":0}],
     "cards":[{"id":"\(tid(60, "aaaaaaaaaaaaaaaa"))","shortLink":"Aaaa1111","name":"[Storefront] One","desc":"Repo: acme/storefront","idList":"l-todo","pos":1},
              {"id":"\(tid(30, "bbbbbbbbbbbbbbbb"))","shortLink":"Bbbb2222","name":"[Storefront] Two","desc":"Repo: acme/storefront","idList":"l-need","pos":1}]}
    """
    let actions = #"[{"type":"commentCard","date":"\#(isoNoon(10))","data":{"text":"Dispatcher | Sergio ask: Verifier run failed: error. Reply anything to re-run verification.","card":{"id":"\#(tid(30, "bbbbbbbbbbbbbbbb"))"}}}]"#
    _ = try s.importBoard(Data(board.utf8), actions: Data(actions.utf8))
    return s
}
/// The moment after the import, so only later writes count.
private func afterImport(_ s: Store) throws -> Date { try s.changes(since: .distantPast).last?.at ?? noon }
private func router(_ s: Store) -> Router {
    Router(store: s, dispatcher: { DispatcherData(cards: ["CF-2": CardState(shortLink: "Bbbb2222", repo: "acme/storefront", phase: .asking, phaseAt: noon.addingTimeInterval(-600), askAt: noon.addingTimeInterval(-600))]) })
}
private func req(_ method: String, _ path: String, query: [String: String] = [:], author: String? = nil, form: [String: String]? = nil, json: String? = nil) -> HTTPRequest {
    var headers: [String: String] = [:]
    if let author { headers["x-cherry-author"] = author }
    var body = Data()
    if let form { body = Data(form.map { "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "")" }.joined(separator: "&").utf8); headers["content-type"] = "application/x-www-form-urlencoded" }
    if let json { body = Data(json.utf8); headers["content-type"] = "application/json" }
    return HTTPRequest(method: method, path: path, query: query, headers: headers, body: body)
}
private func object(_ r: HTTPResponse) -> [String: Any]? { try? JSONSerialization.jsonObject(with: r.body) as? [String: Any] }
private func array(_ r: HTTPResponse) -> [[String: Any]]? { try? JSONSerialization.jsonObject(with: r.body) as? [[String: Any]] }

@Suite struct AgentTests {
    @Test("A1 the Trello-shaped routes answer like the store") func routes() throws {
        let s = try filled(), r = router(s)
        let lists = r.handle(req("GET", "/1/boards/board1/lists"))
        #expect(lists.status == 200 && array(lists)?.map { $0["name"] as? String } == ["Backlog", "To Do", "Needs Sergio"])
        #expect(object(r.handle(req("GET", "/1/cards/Aaaa1111")))?["id"] as? String == "CF-1")
        #expect(r.handle(req("PUT", "/1/cards/CF-1", query: ["idList": "l-need", "pos": "top"], author: "dispatcher")).status == 200)
        #expect((object(r.handle(req("GET", "/1/cards/CF-1")))?["list"] as? [String: Any])?["name"] as? String == "Needs Sergio")
        #expect(r.handle(req("PUT", "/1/cards/CF-1", author: "dispatcher", form: ["desc": "Repo: acme/storefront\nmore & more"])).status == 200)
        let card = array(r.handle(req("GET", "/1/boards/board1/lists")))?.flatMap { ($0["cards"] as? [[String: Any]]) ?? [] }.first { $0["id"] as? String == "CF-1" }
        #expect(card?["desc"] as? String == "Repo: acme/storefront\nmore & more")
        #expect(r.handle(req("POST", "/1/cards/CF-1/actions/comments", query: ["text": "Dispatcher | hello"], author: "dispatcher")).status == 200)
        #expect(r.handle(req("POST", "/1/cards/CF-1/actions/comments", author: "user", form: ["text": "from the body"])).status == 200)
        let comments = try decodeComments(r.handle(req("GET", "/1/cards/CF-1/actions", query: ["filter": "commentCard", "limit": "50"])).body)
        #expect(comments.map(\.text) == ["from the body", "Dispatcher | hello"]) // newest first; same second, so the later write
        let made = r.handle(req("POST", "/1/cards", query: ["idList": "l-need", "name": "Access needed", "pos": "top"], author: "dispatcher", form: ["desc": "Add it"]))
        #expect(made.status == 200 && object(made)?["id"] as? String == "CF-3")
        #expect(r.handle(req("POST", "/1/cards/CF-1/labels", query: ["name": "aging", "color": "red"], author: "dispatcher")).status == 200)
    }

    @Test("S5 replaying a repo removal notice writes one card comment")
    func repoRemovalNoticeIsWrittenOnce() throws {
        let store = try filled()
        let agent = router(store)
        let note = repoRemovedNote(repo: "orchard/web", project: "Garden")
        let path = "/1/cards/CF-1/actions/comments"
        let request = try #require(agentRoute(CherryWriter().comment(card: "CF-1", text: note, once: true)))
        let post = HTTPRequest(method: request.method, path: path, query: [:],
                               headers: Dictionary(uniqueKeysWithValues: request.headers.map { ($0.key.lowercased(), $0.value) }),
                               body: request.body)
        for _ in 0..<2 { #expect(agent.handle(post).status == 200) }
        let read = agent.handle(req("GET", "/1/cards/CF-1/actions"))
        #expect(try decodeComments(read.body).filter { $0.text == note }.count == 1)
    }

    @Test("A2 a write without an author is refused and changes nothing") func author() throws {
        let s = try filled(), r = router(s), cut = try afterImport(s)
        for bad in [nil, "agent:Shop Planner", "someone"] as [String?] {
            #expect(r.handle(req("PUT", "/1/cards/CF-1", query: ["idList": "l-need"], author: bad)).status == 400)
            #expect(r.handle(req("POST", "/1/cards/CF-1/actions/comments", query: ["text": "override: ship it"], author: bad)).status == 400)
            #expect(r.handle(req("POST", "/1/cards", query: ["idList": "l-need", "name": "x"], author: bad)).status == 400)
        }
        #expect(try s.changes(since: cut).isEmpty)
        let r2 = r.handle(req("POST", "/1/cards/CF-1/actions/comments", query: ["text": "fine"], author: "user"))
        let last = try s.changes(since: cut).last
        #expect(r2.status == 200 && last?.author == "user")
    }

    @Test("A3 agent routes write as the agent, and errors say why") func agents() throws {
        let s = try filled(), r = router(s)
        let task = r.handle(req("POST", "/agent/tasks", json: #"{"list":"Backlog","title":"An idea","desc":"","agent":"Shop Planner"}"#))
        #expect(task.status == 200 && object(task)?["id"] as? String == "CF-3")
        let ready = r.handle(req("POST", "/agent/tasks", json: #"{"list":"Ready","title":"[Storefront] x","desc":"","agent":"Shop Planner"}"#))
        #expect(ready.status == 403 && (object(ready)?["error"] as? String)?.contains("To Do or Backlog") == true)
        let bad = r.handle(req("POST", "/agent/tasks", json: #"{"list":"To Do","title":"[Storefront] x","desc":"","agent":"Shop Planner"}"#))
        #expect(bad.status == 403 && (object(bad)?["error"] as? String)?.contains("Repo:") == true)
        let answer = r.handle(req("POST", "/agent/answer", json: #"{"card":"Bbbb2222","agent":"root"}"#))
        #expect(answer.status == 200 && object(answer)?["reply"] as? String == "Retry from where you stopped.")
        #expect(try s.changes(since: noon.addingTimeInterval(-1)).last?.author == "agent:root")
        let status = object(r.handle(req("GET", "/agent/cards/CF-2")))
        #expect(status?["list"] as? String == "Needs Sergio" && status?["shortLink"] as? String == "Bbbb2222" && (status?["ask"] as? String)?.contains("Verifier run failed") == true)
        #expect(r.handle(req("GET", "/agent/cards/CF-99")).status == 404)
        #expect(r.handle(req("PUT", "/1/cards/CF-1", query: ["idList": "l-nope"], author: "dispatcher")).status == 404)
        #expect(r.handle(req("POST", "/agent/tasks", json: "{not json")).status == 400)
        #expect(r.handle(req("DELETE", "/1/cards/CF-1", author: "user")).status == 404)
    }

    @Test("A4 change report and health") func report() throws {
        let s = try filled(), r = router(s), cut = try afterImport(s)
        _ = r.handle(req("POST", "/1/cards/CF-1/actions/comments", query: ["text": "one"], author: "user"))
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let changes = array(r.handle(req("GET", "/changes", query: ["since": f.string(from: cut)])))
        #expect(changes?.count == 1 && changes?.first?["author"] as? String == "user" && changes?.first?["card"] as? String == "CF-1")
        #expect(r.handle(req("GET", "/changes")).status == 400)
        #expect(object(r.handle(req("GET", "/health")))?["ok"] as? Bool == true)
    }

    @Test("A5 the socket is private, replaces a stale file and refuses a second agent") func socket() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cf-\(UUID().uuidString.prefix(8))")
        let path = dir.appendingPathComponent("agent.sock").path
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        _ = FileManager.default.createFile(atPath: path, contents: Data("stale".utf8)) // left over from a crash
        let server = try AgentServer(socket: path, router: router(try filled()))
        #expect((try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        #expect((try FileManager.default.attributesOfItem(atPath: dir.path)[.posixPermissions] as? NSNumber)?.intValue == 0o700)
        let thread = Thread { for _ in 0..<4 { server.serveOne() } } // the second agent's check takes one
        thread.start()
        let health = try rawRequest(path, "GET /health HTTP/1.1\r\nHost: x\r\n\r\n")
        #expect(health.hasPrefix("HTTP/1.1 200") && health.contains(#""ok":true"#))
        let body = "text=hi%20there"
        let posted = try rawRequest(path, "POST /1/cards/CF-1/actions/comments HTTP/1.1\r\nX-Cherry-Author: user\r\nContent-Type: application/x-www-form-urlencoded\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)")
        #expect(posted.hasPrefix("HTTP/1.1 200"))
        #expect(throws: (any Error).self) { try AgentServer(socket: path, router: router(try filled())) } // someone answers there
        _ = try rawRequest(path, "GET /health HTTP/1.1\r\n\r\n")
        server.close()
    }

    @Test("A6 one backup a day, the newest 14 kept") func backups() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cf-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let s = try Store(path: dir.appendingPathComponent("cards.sqlite").path, now: { noon })
        let folder = dir.appendingPathComponent("backups")
        for day in 0..<16 { #expect(try s.backup(into: folder, now: noon.addingTimeInterval(Double(day) * 86_400)) != nil) }
        #expect(try s.backup(into: folder, now: noon.addingTimeInterval(15 * 86_400 + 3_600)) == nil) // same day
        let files = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasSuffix(".sqlite") }.sorted()
        #expect(files.count == 14 && files.first == "cherry-flow-2026-12-10.sqlite" && files.last == "cherry-flow-2026-12-23.sqlite")
        #expect(try Store(path: folder.appendingPathComponent(files.last!).path).resolve("CF-1") == nil) // a readable database
    }
}

/// Sends one request over the socket and returns the whole reply.
private func rawRequest(_ path: String, _ text: String) throws -> String {
    let fd = socket(AF_UNIX, streamType, 0)
    guard fd >= 0 else { throw POSIXError(.EIO) }
    defer { _ = sysClose(fd) }
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    withUnsafeMutableBytes(of: &addr.sun_path) { buf in for (i, b) in path.utf8.prefix(buf.count - 1).enumerated() { buf[i] = b } }
    let ok = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
    guard ok == 0 else { throw POSIXError(.ECONNREFUSED) }
    let bytes = Array(text.utf8)
    _ = bytes.withUnsafeBytes { send(fd, $0.baseAddress, $0.count, 0) }
    var out = Data(), chunk = [UInt8](repeating: 0, count: 4096)
    while true { let n = recv(fd, &chunk, chunk.count, 0); if n <= 0 { break }; out.append(contentsOf: chunk[0..<n]) }
    return String(decoding: out, as: UTF8.self)
}
