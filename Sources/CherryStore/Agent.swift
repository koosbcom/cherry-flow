import Foundation
import CherryCore
import Synchronization
#if canImport(Glibc)
import Glibc
let streamType = Int32(SOCK_STREAM.rawValue)
func sysClose(_ fd: Int32) -> Int32 { Glibc.close(fd) }
#elseif canImport(Darwin)
import Darwin
let streamType = SOCK_STREAM
func sysClose(_ fd: Int32) -> Int32 { Darwin.close(fd) }
#endif

public struct HTTPRequest: Sendable {
    public var method: String, path: String, query: [String: String], headers: [String: String], body: Data
    public init(method: String, path: String, query: [String: String] = [:], headers: [String: String] = [:], body: Data = Data()) {
        self.method = method; self.path = path; self.query = query; self.headers = headers; self.body = body
    }

    /// Whether the body is a form, as the router and the remote allow-list both read it. Media types ignore case.
    var isForm: Bool { (headers["content-type"] ?? "").lowercased().contains("application/x-www-form-urlencoded") }

    enum Parsed { case incomplete, bad(String), done(HTTPRequest) }

    /// From the bytes a client sent. Nil until the head and the whole body are there, and for a request that can't be read.
    static func parse(_ data: Data) -> HTTPRequest? { if case .done(let r) = read(data) { return r }; return nil }

    /// A body comes with Content-Length or chunked; either way the router gets the whole body and a Content-Length.
    static func read(_ data: Data) -> Parsed {
        let bytes = [UInt8](data), crlf: [UInt8] = [13, 10]
        func find(_ needle: [UInt8], from start: Int) -> Int? {
            guard needle.count <= bytes.count else { return nil }
            var i = start
            outer: while i + needle.count <= bytes.count {
                for j in 0..<needle.count where bytes[i + j] != needle[j] { i += 1; continue outer }
                return i
            }
            return nil
        }
        guard let end = find(crlf + crlf, from: 0) else { return bytes.count > 65_536 ? .bad("The request head is too large.") : .incomplete }
        let head = String(decoding: bytes[..<end], as: UTF8.self).components(separatedBy: "\r\n")
        let line = head.first?.split(separator: " ") ?? []
        guard line.count >= 2 else { return .bad("The request line could not be read.") }
        var headers: [String: String] = [:]
        for h in head.dropFirst() { if let i = h.firstIndex(of: ":") { headers[h[..<i].lowercased()] = h[h.index(after: i)...].trimmingCharacters(in: .whitespaces) } }
        var body: [UInt8] = []
        let start = end + 4
        if let coding = headers["transfer-encoding"] {
            // Both framings at once is how requests get smuggled; one of them would be ignored.
            guard coding.lowercased() == "chunked", headers["content-length"] == nil else { return .bad("Send the body with Content-Length or Transfer-Encoding: chunked, not both.") }
            var at = start
            while true {
                guard let lineEnd = find(crlf, from: at) else { return .incomplete }
                let sizeText = String(decoding: bytes[at..<lineEnd], as: UTF8.self).split(separator: ";").first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
                guard !sizeText.isEmpty, sizeText.count <= 8, let size = Int(sizeText, radix: 16), size >= 0 else { return .bad("A chunk size could not be read.") }
                at = lineEnd + 2
                if size == 0 {
                    // No trailers is a bare CRLF; trailers end with an empty line.
                    if bytes.count >= at + 2 && Array(bytes[at..<at + 2]) == crlf { break }
                    guard find(crlf + crlf, from: at) != nil else { return .incomplete }
                    break
                }
                guard bytes.count >= at + size + 2 else { return .incomplete }
                guard Array(bytes[at + size..<at + size + 2]) == crlf else { return .bad("A chunk did not end where its size said.") }
                body += bytes[at..<at + size]
                at += size + 2
            }
            headers["transfer-encoding"] = nil
            headers["content-length"] = String(body.count)
        } else {
            guard let length = Int(headers["content-length"] ?? "0"), length >= 0 else { return .bad("Content-Length must be a number of bytes.") }
            guard bytes.count - start >= length else { return .incomplete }
            body = Array(bytes[start..<start + length])
        }
        let target = String(line[1]), parts = target.split(separator: "?", maxSplits: 1)
        return .done(HTTPRequest(method: String(line[0]), path: String(parts.first ?? ""), query: parts.count > 1 ? formDecode(String(parts[1])) : [:], headers: headers, body: Data(body)))
    }
}

public struct HTTPResponse: Equatable, Sendable {
    public var status: Int, body: Data
    func encoded() -> Data {
        let reason = [200: "OK", 400: "Bad Request", 401: "Unauthorized", 403: "Forbidden", 404: "Not Found", 409: "Conflict", 500: "Internal Server Error", 503: "Service Unavailable"][status] ?? "Error"
        return Data("HTTP/1.1 \(status) \(reason)\r\nContent-Type: application/json; charset=utf-8\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n".utf8) + body
    }
}

func formDecode(_ s: String) -> [String: String] {
    var out: [String: String] = [:]
    for pair in s.split(separator: "&") {
        let kv = pair.split(separator: "=", maxSplits: 1).map { String($0).replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? String($0) }
        if let k = kv.first, !k.isEmpty { out[k] = kv.count > 1 ? kv[1] : "" }
    }
    return out
}

let nonNativeSessionMessage = "session is not from the native agent engine"

private struct BadRequest: Error { var message: String }

/// Turns requests into store calls. Writes through Trello's paths need an author; agents have their own routes.
public final class Router: @unchecked Sendable {
    let store: Store
    let dispatcher: () -> DispatcherData?
    /// The dispatcher's businesses, from its config.json, for project renames. Nil when it can't be read.
    let businesses: () -> Set<String>?
    /// The iPads' tokens. Its routes are for the Mac app on this socket only; the network listener must refuse them.
    let devices: Devices?
    /// The support folder, where `feature-ideas.json` lives. Nil: the devices file's folder, which is the support folder in cherry-agent.
    let support: URL?
    /// The clock the snapshot reads, so tests can fix it.
    let now: () -> Date
    let sessions: AgentSessions?
    /// How long a session command may hold up the other requests.
    let sessionLimit: TimeInterval

    public init(store: Store, dispatcher: @escaping () -> DispatcherData?, businesses: @escaping () -> Set<String>? = { nil }, devices: Devices? = nil, support: URL? = nil, now: @escaping () -> Date = Date.init, sessions: AgentSessions? = nil, sessionLimit: TimeInterval = 120) {
        self.sessionLimit = sessionLimit
        self.store = store; self.dispatcher = dispatcher; self.businesses = businesses; self.devices = devices; self.support = support; self.now = now; self.sessions = sessions
    }

    public func handle(_ r: HTTPRequest) -> HTTPResponse {
        do { return try route(r) }
        catch let e as StoreError {
            let status = switch e { case .noCard, .noList: 404; case .notAllowed: 403; case .notEmpty, .moved, .conflict, .waitsForAccess: 409; case .sqlite: 500 }
            return fail(status, e.message)
        }
        catch let e as BadRequest { return fail(400, e.message) }
        catch { return fail(400, "The request could not be understood.") }
    }

    private func route(_ r: HTTPRequest) throws -> HTTPResponse {
        let p = Router.segments(r.path)
        if p.starts(with: ["agent", "sessions"]) || p == ["agent", "limits"] {
            return handleAgentSession(r, path: p)
        }
        let form = r.isForm ? formDecode(String(decoding: r.body, as: UTF8.self)) : [:]
        func field(_ k: String) -> String? { r.query[k] ?? form[k] }
        func author() throws -> Author {
            switch r.headers["x-cherry-author"] {
            case "dispatcher": return .dispatcher
            case "user": return .user
            default: throw BadRequest(message: "A write needs the header X-Cherry-Author: dispatcher or user.")
            }
        }
        // "*" takes one path segment.
        func route(_ method: String, _ pattern: String) -> [String]? {
            let parts = pattern.split(separator: "/").map(String.init)
            guard r.method == method, parts.count == p.count else { return nil }
            var taken: [String] = []
            for (want, got) in zip(parts, p) { if want == "*" { taken.append(got) } else if want != got { return nil } }
            return taken
        }
        // The version lets the app warn when it and the agent differ (CF-365).
        if route("GET", "health") != nil { return try ok(["ok": true, "version": appVersion]) }
        // The app sees renamed businesses under their new names; the dispatcher and agents see the titles they take cards by.
        let app = r.headers["x-cherry-client"] == cherryFlowStoreMarker
        if route("GET", "agent/credentials/waiting") != nil {
            let waiting: [[String: Any]] = try store.waitingForAccess().map { ["card": $0.card, "project": $0.project, "names": $0.names] }
            return HTTPResponse(status: 200, body: try JSONSerialization.data(withJSONObject: waiting, options: [.sortedKeys]))
        }
        if route("GET", "1/boards/*/lists") != nil { return HTTPResponse(status: 200, body: try store.lists(shown: app)) }
        if let id = route("GET", "1/cards/*")?.first { return HTTPResponse(status: 200, body: try store.card(id, shown: app, includeDesc: r.query["includeDesc"] == "1")) }
        if let id = route("PUT", "1/cards/*")?.first {
            let a = try author(), list = field("idList"), name = form["name"] ?? r.query["name"], desc = form["desc"] ?? r.query["desc"]
            guard list != nil || name != nil || desc != nil else { throw BadRequest(message: "Nothing to change: send idList, name or desc.") }
            let comment = form["comment"].flatMap { $0.isEmpty ? nil : $0 }
            if comment != nil, list == nil { throw BadRequest(message: "A comment goes with a move only; post it on its own otherwise.") }
            // CF-312: the combined write is the user's "Mark as delivered"; nobody else makes it.
            if comment != nil, a != .user { throw StoreError.notAllowed("Only the user moves a card and comments on it in one write.") }
            try store.updateCard(id, name: name, desc: desc, toList: list, ifList: field("ifList"), ifDesc: form["ifDesc"] ?? r.query["ifDesc"], ifNoNewerThan: field("ifNoNewerThan"), comment: comment, by: a)
            return HTTPResponse(status: 200, body: try store.card(id, shown: app))
        }
        if let id = route("POST", "1/cards/*/actions/comments")?.first {
            let a = try author()
            guard let text = field("text"), !text.isEmpty else { throw BadRequest(message: "A comment needs text.") }
            if field("once") == "1" {
                try store.comment(id, text, by: a, once: true)
                return try ok(["ok": true])
            }
            try store.comment(id, text, by: a)
            let newest = (try JSONSerialization.jsonObject(with: store.comments(id)) as? [Any])?.first ?? [String: Any]()
            return HTTPResponse(status: 200, body: try JSONSerialization.data(withJSONObject: newest, options: [.sortedKeys]))
        }
        if let id = route("GET", "1/cards/*/actions")?.first { return HTTPResponse(status: 200, body: try store.comments(id, limit: r.query["limit"].flatMap { Int($0) } ?? 50)) }
        if route("POST", "1/cards") != nil {
            let a = try author()
            guard let list = field("idList"), let name = field("name"), !name.isEmpty else { throw BadRequest(message: "A new card needs idList and name.") }
            return HTTPResponse(status: 200, body: try store.createCard(list: list, name: name, desc: form["desc"] ?? r.query["desc"] ?? "", by: a))
        }
        if let id = route("POST", "1/cards/*/labels")?.first {
            let a = try author()
            guard let name = field("name"), !name.isEmpty else { throw BadRequest(message: "A label needs a name.") }
            try store.label(id, name, color: field("color") ?? "red", by: a)
            return try ok([:])
        }
        if route("POST", "agent/tasks") != nil {
            struct Task: Decodable { var list: String; var title: String; var desc: String?; var agent: String }
            let t = try decode(Task.self, r.body)
            guard let kind = ListKind(listName: t.list) else { throw BadRequest(message: "There is no list called \(t.list).") }
            return try ok(["id": try store.createTask(kind, title: t.title, desc: t.desc ?? "", agent: try named(t.agent))])
        }
        if route("POST", "agent/features") != nil {
            struct Feature: Decodable { var cards: [NewFeatureCard] }
            let a = try author(), cards = try decode(Feature.self, r.body).cards
            do { return try ok(["created": try store.createFeature(cards, by: a)]) }
            catch StoreError.notAllowed(let why) {
                // The store starts a refusal with the card's ref, so the app can reopen the plan on that card.
                var body: [String: Any] = ["error": why]
                if let card = cards.first(where: { why.hasPrefix($0.ref + ": ") }) { body["card"] = card.ref }
                return HTTPResponse(status: 403, body: try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys]))
            }
        }
        // Step 5: renaming and deleting projects and features, by the user from the app.
        if route("POST", "agent/projects/rename") != nil {
            struct Rename: Decodable { var from: String; var to: String }
            let a = try author(), body = try decode(Rename.self, r.body)
            return try ok(["changed": try store.renameProject(body.from, to: body.to, by: a, businesses: businesses())])
        }
        if route("POST", "agent/topics/rename") != nil {
            struct Rename: Decodable { var cards: [String]; var from: String; var to: String }
            let a = try author(), body = try decode(Rename.self, r.body)
            return try ok(["changed": try store.renameTopic(cards: body.cards, from: body.from, to: body.to, by: a)])
        }
        if route("POST", "agent/discard") != nil {
            struct Discard: Decodable { var cards: [String] }
            let a = try author(), body = try decode(Discard.self, r.body)
            return try ok(["moved": try store.discard(body.cards, by: a)])
        }
        if route("POST", "agent/answer") != nil {
            struct Answer: Decodable { var card: String; var agent: String }
            let a = try decode(Answer.self, r.body)
            guard let data = dispatcher() else { throw StoreError.notAllowed("The dispatcher's state.json could not be read, so nobody can tell whether it would read an answer. Try again in a minute.") }
            let card = try store.resolve(a.card)?.cf ?? a.card
            return try ok(["card": card, "reply": try store.answer(a.card, agent: try named(a.agent), dispatcher: data)])
        }
        // iPad tokens: the token is in the answer to POST only, never in a list.
        if route("POST", "agent/devices") != nil {
            struct Add: Decodable { var name: String }
            let name = try decode(Add.self, r.body).name
            return try ok(["name": try Devices.checked(name), "token": try paired().add(name: name)])
        }
        if route("GET", "agent/devices") != nil {
            let iso = ISO8601DateFormatter()
            let rows: [[String: Any]] = try paired().list().map { d in
                var row: [String: Any] = ["name": d.name, "created": iso.string(from: d.created)]
                if let seen = d.lastSeen { row["lastSeen"] = iso.string(from: seen) }
                return row
            }
            return HTTPResponse(status: 200, body: try JSONSerialization.data(withJSONObject: rows, options: [.sortedKeys]))
        }
        if route("POST", "agent/devices/remove") != nil {
            struct Remove: Decodable { var name: String }
            let name = try decode(Remove.self, r.body).name
            try paired().remove(name: name)
            return try ok(["removed": name])
        }
        // The iPad's routes (RemoteRoutes.swift).
        if route("GET", "remote/snapshot") != nil { return try remoteSnapshot() }
        if route("POST", "remote/feature-ideas") != nil { return addFeatureIdea(r) }
        if let id = route("GET", "agent/cards/*")?.first { return HTTPResponse(status: 200, body: try store.status(id)) }
        if route("GET", "changes") != nil {
            guard let since = r.query["since"].flatMap(isoDate) else { throw BadRequest(message: "Send since as an ISO 8601 date.") }
            let rows: [[String: Any]] = try store.changes(since: since).map { ["at": $0.at.timeIntervalSince1970, "card": $0.card, "kind": $0.kind, "author": $0.author, "detail": $0.detail] }
            return HTTPResponse(status: 200, body: try JSONSerialization.data(withJSONObject: rows, options: [.sortedKeys]))
        }
        return fail(404, "There is no \(r.method) \(r.path).")
    }

    /// The path as routes match it. The remote allow-list uses the same split, so the two never disagree on a path.
    static func segments(_ path: String) -> [String] { path.split(separator: "/").map { String($0).removingPercentEncoding ?? String($0) } }

    static func failure(_ status: Int, _ message: String) -> HTTPResponse {
        HTTPResponse(status: status, body: (try? JSONSerialization.data(withJSONObject: ["error": message], options: [.sortedKeys])) ?? Data())
    }

    private func paired() throws -> Devices {
        guard let devices else { throw StoreError.notAllowed("This agent keeps no devices.") }
        return devices
    }
    private func named(_ agent: String) throws -> String {
        let name = agent.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 60, !name.contains("|"), !name.contains("\n") else { throw BadRequest(message: "Say which agent is asking, in up to 60 characters.") }
        return name
    }
    private func decode<T: Decodable>(_ t: T.Type, _ body: Data) throws -> T {
        do { return try JSONDecoder().decode(t, from: body) } catch { throw BadRequest(message: "The body is not the JSON this route takes.") }
    }
    private func ok(_ object: [String: Any]) throws -> HTTPResponse { HTTPResponse(status: 200, body: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) }
    private func fail(_ status: Int, _ message: String) -> HTTPResponse { Router.failure(status, message) }
}

/// Runs session commands on Dispatch threads of their own.
private final class SessionExecutor: TaskExecutor {
    private let queue = DispatchQueue(label: "cherry-agent.sessions", attributes: .concurrent)
    func enqueue(_ job: consuming ExecutorJob) {
        let job = UnownedJob(job)
        queue.async { job.runSynchronously(on: self.asUnownedTaskExecutor()) }
    }
}

private let sessionExecutor = SessionExecutor()

private extension Router {
    // The socket serves on a blocking thread, one request at a time, so a session command gets a limit: past it the caller is told
    // and the other requests go on. The command runs on its own queue, because a busy Swift pool must not keep it from starting.
    func handleAgentSession(_ request: HTTPRequest, path: [String]) -> HTTPResponse {
        if path.count > 2, !path[2].hasPrefix("cf-") { return fail(404, nonNativeSessionMessage) }
        guard let sessions else { return fail(503, "Native agent sessions are unavailable.") }
        let result = Mutex<HTTPResponse?>(nil)
        let ready = DispatchSemaphore(value: 0)
        Task.detached(executorPreference: sessionExecutor) {
            let reply: HTTPResponse
            do {
                reply = try await self.sessionRoute(request, path: path, sessions: sessions)
            } catch let error as BadRequest {
                reply = self.fail(400, error.message)
            } catch let error as AgentSessionError {
                let status = error == .notFound || error == .requestNotFound ? 404 : 409
                reply = self.fail(status, error.localizedDescription)
            } catch let error as any AgentDriverProblem {
                reply = self.fail(409, error.localizedDescription)
            } catch {
                reply = self.fail(500, "The native agent command failed.")
            }
            result.withLock { $0 = reply }
            ready.signal()
        }
        guard ready.wait(timeout: .now() + sessionLimit) == .success else {
            return fail(504, "The native agent command did not answer within \(Int(sessionLimit)) seconds. It may still finish: check the session before you try again.")
        }
        return result.withLock { $0! }
    }

    func sessionRoute(_ r: HTTPRequest, path: [String], sessions: AgentSessions) async throws -> HTTPResponse {
        switch (r.method, Array(path.dropFirst())) {
        case ("GET", ["limits"]):
            return try await sessionJSON(sessions.limits())
        case ("GET", ["sessions"]):
            guard let card = r.query["card"] else { return try await sessionJSON(sessions.activity()) }
            guard !card.isEmpty else { throw BadRequest(message: "Send a card query parameter.") }
            return try await sessionJSON(sessions.sessions(card: card))
        case ("POST", ["sessions"]):
            let body = try decode(SessionStartBody.self, r.body)
            let model = try body.selection.validated()
            guard body.cwd.hasPrefix("/"), !body.cwd.contains("\0") else {
                throw BadRequest(message: "The session directory must be an absolute path.")
            }
            let access: AgentAccess
            switch body.access ?? "readOnly" {
            case "full": access = .full
            case "readOnly": access = .readOnly
            default: throw BadRequest(message: "Unknown agent access mode.")
            }
            let id = try await sessions.start(card: body.card ?? "", role: body.role ?? "", title: body.title ?? "",
                                              provider: model.provider, model: model.name, effort: model.effort,
                                              cwd: URL(fileURLWithPath: body.cwd, isDirectory: true), access: access, prompt: body.prompt)
            return try sessionJSON(["thread": id])
        default:
            guard path.count == 3 || path.count == 4 else { return fail(404, "No such route.") }
            return try await existingSessionRoute(r, id: path[2], action: path.count == 4 ? path[3] : "", sessions: sessions)
        }
    }

    func existingSessionRoute(_ r: HTTPRequest, id: String, action: String, sessions: AgentSessions) async throws -> HTTPResponse {
        switch (r.method, action) {
        case ("GET", ""):
            if r.query["model"] == "1" { return try await sessionJSON(sessions.modelSelection(id)) }
            return try await sessionJSON(sessions.status(id))
        case ("GET", "events"):
            guard let since = Int64(r.query["since"] ?? "0"), since >= 0 else {
                throw BadRequest(message: "The event cursor must be a nonnegative integer.")
            }
            return try await sessionJSON(sessions.events(id, since: since))
        case ("GET", "last"):
            return try await sessionJSON(sessions.last(id, assistantOnly: r.query["assistant"] == "1", currentTurn: r.query["current"] == "1"))
        case ("GET", "pending"):
            return try await sessionJSON(sessions.pending(id))
        case ("POST", "send"):
            let body = try decode(SessionTextBody.self, r.body)
            let cwd = try body.cwd.map { path in
                guard path.hasPrefix("/"), !path.contains("\0") else {
                    throw BadRequest(message: "The session directory must be an absolute path.")
                }
                return URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
            }
            try await sessions.send(id, text: body.text, cwd: cwd, delivery: body.delivery)
        case ("POST", "answer"):
            let body = try decode(SessionAnswerBody.self, r.body)
            try await sessions.answer(id, requestId: body.requestId, text: body.text)
        case ("POST", "stop"):
            try await sessions.stop(id)
        case ("POST", "settle"):
            try await sessions.settle(id)
        case ("POST", "switch"):
            let model = try decode(SessionModelBody.self, r.body).validated()
            try await sessions.switchProvider(id, provider: model.provider, model: model.name, effort: model.effort)
        default:
            return fail(404, "No such route.")
        }
        return try sessionJSON(["ok": true])
    }

    func sessionJSON(_ value: some Encodable) throws -> HTTPResponse {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return HTTPResponse(status: 200, body: try encoder.encode(value))
    }
}

private struct SessionStartBody: Decodable {
    let cwd: String
    let prompt: String
    let provider: String
    let model: String?
    let effort: String?
    let card: String?
    let role: String?
    let title: String?
    let access: String?

    var selection: SessionModelBody { SessionModelBody(provider: provider, model: model, effort: effort) }
}

private struct SessionTextBody: Decodable {
    let text: String
    let cwd: String?
    let delivery: String?
}

private struct SessionAnswerBody: Decodable {
    let requestId: String
    let text: String
}

private struct SessionModelBody: Decodable {
    let provider: String
    let model: String?
    let effort: String?

    func validated() throws -> (provider: AgentProvider, name: String, effort: Effort) {
        guard let provider = AgentProvider(rawValue: provider) else { throw BadRequest(message: "Unknown agent provider.") }
        guard let effort = Effort(rawValue: effort ?? "medium") else { throw BadRequest(message: "Unknown agent effort.") }
        return (provider, model ?? "default", effort)
    }
}

/// HTTP on a Unix socket that only this user can open, and optionally on 127.0.0.1 for `tailscale serve` (CF-206). One request at a time.
public final class AgentServer: @unchecked Sendable {
    private let fd: Int32
    private let path: String
    private let router: Router
    /// The loopback listener, or -1 when there is none.
    private var remoteFD: Int32 = -1
    /// The port the loopback listener got, read back from the socket; nil when it is off.
    public private(set) var remotePort: Int?
    private let log: @Sendable (String) -> Void
    /// Tests watch what reaches the router.
    var onRequest: ((HTTPRequest) -> Void)?
    /// The most time one connection may take to send its request and take the reply, whichever listener it came on.
    /// Requests are served one at a time, so this bounds how long a slow client holds up everyone else.
    var ioLimit: TimeInterval = 5

    /// With `remotePort`, also listens on 127.0.0.1 at that port (0: any free one). That listener needs the router's devices.
    public init(socket path: String, router: Router, remotePort: Int? = nil, log: @escaping @Sendable (String) -> Void = { _ in }) throws {
        self.path = path; self.router = router; self.log = log
        signal(SIGPIPE, SIG_IGN)
        if let remotePort {
            guard (0...65_535).contains(remotePort) else { throw StoreError.notAllowed("The remote port must be 0 to 65535, not \(remotePort).") }
            guard router.devices != nil else { throw StoreError.notAllowed("The remote listener needs the devices file to check tokens.") }
        }
        let dir = (path as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        // The folder is what keeps the socket private between bind and chmod. No umask: it is process-wide and would race other threads' files.
        guard chmod(dir, 0o700) == 0 else { throw StoreError.notAllowed("Could not make \(dir) private (0700).") }
        guard path.utf8.count < MemoryLayout.size(ofValue: sockaddr_un().sun_path) else { throw StoreError.notAllowed("The socket path is too long: \(path)") }
        if FileManager.default.fileExists(atPath: path) {
            if AgentServer.answers(path) { throw StoreError.notAllowed("Another CherryAgent is already running on \(path).") }
            unlink(path) // left over from a crash
        }
        fd = socket(AF_UNIX, streamType, 0)
        guard fd >= 0 else { throw StoreError.sqlite("could not make a socket") }
        var addr = AgentServer.address(path)
        let bound = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        guard bound == 0, chmod(path, 0o600) == 0, listen(fd, 16) == 0 else { _ = sysClose(fd); throw StoreError.sqlite("could not listen on \(path)") }
        if let remotePort {
            do { (remoteFD, self.remotePort) = try AgentServer.loopback(remotePort) } catch { close(); throw error }
        }
    }

    /// A listener bound to 127.0.0.1 only, never the Tailscale interface: Serve proxies to loopback.
    private static func loopback(_ port: Int) throws -> (Int32, Int) {
        let s = socket(AF_INET, streamType, 0)
        guard s >= 0 else { throw StoreError.sqlite("could not make a TCP socket") }
        var yes: Int32 = 1
        setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        #if canImport(Darwin)
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(UInt16(port).bigEndian)
        addr.sin_addr.s_addr = loopbackAddress
        let bound = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        guard bound == 0, listen(s, 16) == 0 else { _ = sysClose(s); throw StoreError.notAllowed("Could not listen on 127.0.0.1:\(port); is the port taken?") }
        var got = sockaddr_in(), length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &got) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(s, $0, &length) } }
        guard named == 0 else { _ = sysClose(s); throw StoreError.sqlite("could not read the port of 127.0.0.1:\(port)") }
        return (s, Int(UInt16(bigEndian: got.sin_port)))
    }

    private static let loopbackAddress = UInt32(0x7f00_0001).bigEndian

    /// Handles what came in on either listener. With a wait, returns false when nothing came in time.
    @discardableResult public func serveOne(waitingAtMost milliseconds: Int32 = -1) -> Bool {
        var fds = [pollfd(fd: fd, events: Int16(POLLIN), revents: 0)]
        if remoteFD >= 0 { fds.append(pollfd(fd: remoteFD, events: Int16(POLLIN), revents: 0)) }
        guard poll(&fds, nfds_t(fds.count), milliseconds) > 0 else { return false }
        if fds[0].revents & Int16(POLLIN) != 0 { serveSocket() }
        if fds.count > 1, fds[1].revents & Int16(POLLIN) != 0 { serveRemote() }
        return true
    }

    private func serveSocket() {
        let client = accept(fd, nil, nil)
        guard client >= 0 else { return }
        defer { _ = sysClose(client) }
        let deadline = Date().addingTimeInterval(ioLimit)
        switch AgentServer.read(client, until: deadline) {
        case .incomplete: return // gave up, or someone only checked that we are here
        case .bad(let why): AgentServer.write(Router.failure(400, why).encoded(), to: client, until: deadline)
        case .done(var request):
            // Only the remote listener names a device, so no route ever sees one a client made up.
            request.headers["x-cherry-device"] = nil
            onRequest?(request)
            let reply = router.handle(request)
            // The limit is on the client's I/O, not on our own routing: a slow write must not lose a reply that already changed the store.
            AgentServer.write(reply.encoded(), to: client, until: Date().addingTimeInterval(ioLimit))
        }
    }

    private func serveRemote() {
        var peer = sockaddr_in(), length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let client = withUnsafeMutablePointer(to: &peer) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { accept(remoteFD, $0, &length) } }
        guard client >= 0 else { return }
        defer { _ = sysClose(client) }
        // Bound to 127.0.0.1, so this only fails for another loopback address; such a peer gets no reply.
        guard Int32(peer.sin_family) == AF_INET, peer.sin_addr.s_addr == AgentServer.loopbackAddress, let devices = router.devices else { return }
        let deadline = Date().addingTimeInterval(ioLimit)
        switch AgentServer.read(client, until: deadline) {
        case .incomplete: return
        case .bad(let why):
            log("remote - - - 400")
            AgentServer.write(Router.failure(400, why).encoded(), to: client, until: deadline)
        case .done(let request):
            let (reply, device) = RemoteListener.respond(request, router: router, devices: devices)
            // Method and path only: never a header, so never the token.
            log("remote \(device) \(request.method) \(request.path) \(reply.status)")
            AgentServer.write(reply.encoded(), to: client, until: Date().addingTimeInterval(ioLimit))
        }
    }

    /// Waits until the client can be read or written, or the deadline passes.
    private static func wait(_ client: Int32, for events: Int32, until deadline: Date) -> Bool {
        while true {
            let left = deadline.timeIntervalSinceNow
            guard left > 0 else { return false }
            var p = pollfd(fd: client, events: Int16(events), revents: 0)
            let n = poll(&p, 1, Int32(min(left * 1000, 60_000).rounded(.up)))
            if n > 0 { return true }
            if n < 0 && errno == EINTR { continue }
            if n == 0 { continue } // loop to recheck the deadline
            return false
        }
    }

    private static func nonBlocking(_ client: Int32) { _ = fcntl(client, F_SETFL, fcntl(client, F_GETFL) | O_NONBLOCK) }

    private static func read(_ client: Int32, until deadline: Date) -> HTTPRequest.Parsed {
        nonBlocking(client)
        var data = Data(), chunk = [UInt8](repeating: 0, count: 65_536)
        while data.count < 32 << 20 {
            guard wait(client, for: Int32(POLLIN), until: deadline) else { return .incomplete }
            let n = recv(client, &chunk, chunk.count, 0)
            if n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) { continue }
            if n <= 0 { return .incomplete }
            data.append(contentsOf: chunk[0..<n])
            let parsed = HTTPRequest.read(data)
            if case .incomplete = parsed { continue }
            return parsed
        }
        return .bad("The request is too large.")
    }

    private static func write(_ reply: Data, to client: Int32, until deadline: Date) {
        nonBlocking(client)
        reply.withUnsafeBytes { buf in
            var sent = 0
            while sent < buf.count, wait(client, for: Int32(POLLOUT), until: deadline) {
                let n = send(client, buf.baseAddress! + sent, buf.count - sent, 0)
                if n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) { continue }
                if n <= 0 { break }
                sent += n
            }
        }
    }

    public func close() {
        _ = sysClose(fd); unlink(path)
        if remoteFD >= 0 { _ = sysClose(remoteFD); remoteFD = -1 }
    }

    static func address(_ path: String) -> sockaddr_un {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in for (i, b) in path.utf8.prefix(buf.count - 1).enumerated() { buf[i] = b } }
        return addr
    }

    public static func answers(_ path: String) -> Bool {
        let s = socket(AF_UNIX, streamType, 0)
        guard s >= 0 else { return false }
        defer { _ = sysClose(s) }
        var addr = address(path)
        return withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(s, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } } == 0
    }
}

extension AgentServer {
    /// The pid of the process listening on the socket, when the system says. Nil on Linux, or when nothing answers.
    public static func listenerPID(_ path: String) -> Int32? {
        #if canImport(Darwin)
        let s = socket(AF_UNIX, streamType, 0)
        guard s >= 0 else { return nil }
        defer { _ = sysClose(s) }
        var addr = address(path)
        let connected = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(s, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        guard connected == 0 else { return nil }
        var pid: pid_t = 0
        var size = socklen_t(MemoryLayout<pid_t>.size)
        guard getsockopt(s, SOL_LOCAL, LOCAL_PEERPID, &pid, &size) == 0, pid > 0 else { return nil }
        return pid
        #else
        return nil
        #endif
    }
}

/// CF-363: `agent.lock` in the data folder, held with flock for the life of the process, so only one agent serves a database.
public final class AgentLock: @unchecked Sendable {
    public enum Outcome { case held(AgentLock), busy(pid: Int32?) }
    private let fd: Int32
    private init(fd: Int32) { self.fd = fd }

    /// Takes the lock without waiting. Busy carries the pid the holder wrote, when it can be read.
    /// The file is never closed on purpose: the kernel frees the lock when the process exits, however it exits.
    public static func take(folder: String) throws -> Outcome {
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let path = (folder as NSString).appendingPathComponent("agent.lock")
        let fd = open(path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw StoreError.notAllowed("Could not open \(path).") }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            let held = errno == EWOULDBLOCK
            let text = (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
            _ = sysClose(fd)
            guard held else { throw StoreError.notAllowed("Could not lock \(path).") }
            return .busy(pid: Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)))
        }
        let pid = Array("\(getpid())\n".utf8)
        _ = ftruncate(fd, 0)
        _ = pid.withUnsafeBytes { pwrite(fd, $0.baseAddress, $0.count, 0) }
        return .held(AgentLock(fd: fd))
    }
}

/// CF-363: what the serve loop does on the side: a backup a day (checked hourly) and a WAL truncate at least once an hour.
public final class Housekeeping {
    private let store: Store
    private let backups: URL
    private let keep: () -> Int
    private let log: (String) -> Void
    private var lastBackup: Date
    private var lastCheckpoint: Date

    /// `keep` is read at each backup (Settings ▸ Advanced). `start` is when the hour counts from.
    public init(store: Store, backups: URL, keep: @escaping () -> Int, start: Date, log: @escaping (String) -> Void) {
        self.store = store; self.backups = backups; self.keep = keep; self.log = log
        lastBackup = start; lastCheckpoint = start
    }

    public func backUp(now: Date) {
        lastBackup = now
        do { if let file = try store.backup(into: backups, now: now, keep: keep()) { log("backup \(file.lastPathComponent)") } } catch { log("backup failed: \(error)") }
    }

    /// Called after each wait of the serve loop, which waits at most a minute.
    public func tick(now: Date) {
        if now.timeIntervalSince(lastBackup) > 3_600 { backUp(now: now) }
        if now.timeIntervalSince(lastCheckpoint) >= 3_600 {
            lastCheckpoint = now
            do { try store.checkpoint(); log("wal checkpoint") } catch { log("wal checkpoint failed: \(error)") }
        }
    }
}

/// Gives the serve process a supervisor whose work can run while the socket is blocked in poll.
public func startAgentSessions(databasePath: String, log: @escaping @Sendable (String) -> Void) throws -> AgentSessions {
    let sessions = try AgentSessions(databasePath: databasePath, log: log)
    Task.detached {
        do { try await sessions.recover() } catch { log("agent session startup recovery failed") }
    }
    Task.detached { [weak sessions] in
        while let sessions {
            do { try await sessions.cleanUp() } catch { log("agent conversation cleanup failed") }
            do { try await Task.sleep(for: .seconds(3_600)) } catch { return }
        }
    }
    return sessions
}
