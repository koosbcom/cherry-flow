import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// T3Client drives T3 Code over its own HTTP and WebSocket API, so neither the dispatcher nor the helpers need node or T3's Node command-line tool.
// The wire formats follow that tool's v1.4.30: GET /api/orchestration/shell and /threads/<id>, and one WebSocket request per command
// on /ws?orchestrationProtocol=2 (`orchestration.launchThread`, `orchestration.dispatchCommand`).

public enum T3Error: Error, Equatable, Sendable, LocalizedError, CustomStringConvertible {
    /// T3 answered 401 or 403: the token Cherry Flow holds no longer works.
    case tokenRejected
    /// Nothing answered, or the connection broke.
    case unreachable(String)
    case http(Int)
    /// T3 refused a command; the text is T3's own.
    case rpc(String)
    /// T3 answered in a shape this client does not know, or the thing asked for is not there.
    case unexpected(String)

    public var message: String {
        switch self {
        case .tokenRejected: coreText("T3 rejected Cherry Flow's token. Connect T3 again in Settings.", table: "AppMessages")
        case .unreachable(let why): "T3 is not reachable (\(why))"
        case .http(let code): "T3 answered with HTTP \(code)"
        case .rpc(let why): why
        case .unexpected(let why): why
        }
    }

    public var errorDescription: String? { message }
    /// The app shows errors as `"\(error)"`, so a T3 error reads as its sentence.
    public var description: String { message }
}

public struct T3HTTPReply: Sendable {
    public var status: Int
    public var body: Data
    public init(status: Int, body: Data) { self.status = status; self.body = body }
}

/// How T3Client reaches T3. Tests replay recorded frames through a fake one.
public protocol T3Transport: Sendable {
    /// One authorised GET on T3's HTTP API. `path` starts with `/`.
    func get(_ path: String) async throws -> T3HTTPReply
    /// Sends one request frame on the WebSocket and returns every frame T3 sent back, up to the one that ends the request.
    func rpc(_ request: Data) async throws -> [Data]
}

/// The frames T3's WebSocket sends: a single object or an array of them, tagged `Ping`, `Exit`, `Defect` and others.
enum T3Frames {
    static func messages(_ frame: Data) -> [[String: Any]] {
        let any = try? JSONSerialization.jsonObject(with: frame)
        if let one = any as? [String: Any] { return [one] }
        return any as? [[String: Any]] ?? []
    }

    static func hasPing(_ frame: Data) -> Bool { messages(frame).contains { $0["_tag"] as? String == "Ping" } }

    /// The frame ends request `id`: its exit, or a defect.
    static func ends(_ frame: Data, id: String) -> Bool {
        messages(frame).contains { m in
            let tag = m["_tag"] as? String
            return tag == "Defect" || (tag == "Exit" && m["requestId"] as? String == id)
        }
    }

    /// The value request `id` exited with, or T3's reason for failing it.
    static func result(_ frames: [Data], id: String) throws -> Any? {
        for m in frames.flatMap(messages) {
            switch m["_tag"] as? String {
            case "Exit" where m["requestId"] as? String == id:
                let exit = m["exit"] as? [String: Any] ?? [:]
                if exit["_tag"] as? String == "Success" { return exit["value"] is NSNull ? nil : exit["value"] }
                throw T3Error.rpc(reason(exit["cause"] ?? exit))
            case "Defect":
                throw T3Error.rpc("T3 defect: \(text(m).prefix(800))")
            default: continue
            }
        }
        throw T3Error.unexpected("T3 closed the request without an answer")
    }

    /// The first `message` inside a failure, the way T3's own command-line tool shows it; else the failure itself.
    static func reason(_ cause: Any) -> String {
        func find(_ v: Any) -> String? {
            if let d = v as? [String: Any] {
                if let m = d["message"] as? String, !m.isEmpty { return m }
                return d.values.lazy.compactMap(find).first
            }
            return (v as? [Any])?.lazy.compactMap(find).first
        }
        return find(cause) ?? String(text(cause).prefix(1500))
    }

    static func text(_ v: Any) -> String {
        guard JSONSerialization.isValidJSONObject(v), let d = try? JSONSerialization.data(withJSONObject: v, options: .sortedKeys) else { return "\(v)" }
        return String(decoding: d, as: UTF8.self)
    }
}

/// The real transport: URLSession for HTTP, URLSessionWebSocketTask for commands, with the token in every request.
public struct T3HTTPTransport: T3Transport {
    public let base: URL
    let token: String
    let session: URLSession
    let timeout: TimeInterval

    public init(base: URL, token: String, session: URLSession = .shared, timeout: TimeInterval = 60) {
        self.base = base; self.token = token; self.session = session; self.timeout = timeout
    }

    private var root: String {
        var s = base.absoluteString
        while s.hasSuffix("/") { s.removeLast() }
        return s
    }

    public func request(_ path: String) -> URLRequest {
        var r = t3ShellRequest(base: base, token: token)
        r.url = URL(string: root + path)
        return r
    }

    public var socketRequest: URLRequest {
        var r = request("/ws?orchestrationProtocol=2")
        r.url = URL(string: "ws" + root.dropFirst("http".count) + "/ws?orchestrationProtocol=2")
        return r
    }

    public func get(_ path: String) async throws -> T3HTTPReply {
        do {
            let (data, response) = try await session.data(for: request(path))
            return T3HTTPReply(status: (response as? HTTPURLResponse)?.statusCode ?? 0, body: data)
        } catch {
            throw T3Error.unreachable(error.localizedDescription)
        }
    }

    public func rpc(_ request: Data) async throws -> [Data] {
        let id = (try? JSONSerialization.jsonObject(with: request) as? [String: Any])?["id"] as? String ?? "1"
        let task = session.webSocketTask(with: socketRequest)
        task.resume()
        let limit = timeout
        let timer = Task { try await Task.sleep(nanoseconds: UInt64(limit * 1_000_000_000)); task.cancel() }
        defer { timer.cancel(); task.cancel(with: .normalClosure, reason: nil) }
        do {
            try await task.send(.string(String(decoding: request, as: UTF8.self)))
            var frames: [Data] = []
            while true {
                let frame: Data
                switch try await task.receive() {
                case .string(let s): frame = Data(s.utf8)
                case .data(let d): frame = d
                @unknown default: continue
                }
                frames.append(frame)
                if T3Frames.hasPing(frame) { try await task.send(.string(#"{"_tag":"Pong"}"#)) }
                if T3Frames.ends(frame, id: id) { return frames }
            }
        } catch {
            // A refused upgrade shows up as a failed receive; the handshake's status says why.
            if let code = (task.response as? HTTPURLResponse)?.statusCode, let e = t3HTTPStatusError(code) { throw e }
            throw T3Error.unreachable(error.localizedDescription)
        }
    }
}

private typealias JSON = [String: Any]

private extension Dictionary where Key == String, Value == Any {
    func str(_ k: String) -> String? { self[k] as? String }
    func obj(_ k: String) -> JSON? { self[k] as? JSON }
    func arr(_ k: String) -> [JSON] { self[k] as? [JSON] ?? [] }
}

/// T3 Code's threads, driven over its own API.
public struct T3Client: T3Threads {
    /// T3 versions this client was checked against: `CFBundleShortVersionString` of the T3 Code app on the Mac it was built on.
    /// `selfTest` accepts any version with the same major.minor as one of these.
    public static let testedVersions: Set<String> = ["0.1.7"]
    /// Effort option names per provider when no thread shows one yet (same table as T3's command-line tool).
    static let effortKeys = ["codex": "reasoningEffort", "cursor": "reasoning_effort", "opencode": "variant", "muse": "reasoningEffort", "grok": "reasoningEffort"]
    /// Request kinds that are not a question or an approval for a person.
    static let skipKinds: Set<String> = ["dynamic_tool_call", "auth_refresh"]

    let transport: any T3Transport
    /// What `server-runtime.json` says T3 runs (`serverVersion`).
    public let serverVersion: String?
    let newID: @Sendable () -> String

    public init(transport: any T3Transport, serverVersion: String?, newID: @escaping @Sendable () -> String = { UUID().uuidString.lowercased() }) {
        self.transport = transport; self.serverVersion = serverVersion; self.newID = newID
    }

    /// The client for the T3 on this Mac, from its `server-runtime.json` and Cherry Flow's token.
    public static func local(runtimeJSON: Data, token: String) throws -> T3Client {
        T3Client(transport: T3HTTPTransport(base: try t3BaseURL(runtimeJSON: runtimeJSON), token: token), serverVersion: t3ServerVersion(runtimeJSON: runtimeJSON))
    }

    /// Major and minor of a version such as `0.1.9-beta`; nil when it has no two numbers.
    static func majorMinor(_ version: String) -> [Int]? {
        let core = version.split(whereSeparator: { $0 == "-" || $0 == "+" }).first.map(String.init) ?? ""
        let parts = core.split(separator: ".", omittingEmptySubsequences: false).prefix(2).compactMap { Int($0) }
        return parts.count == 2 ? parts : nil
    }

    public static func supports(_ version: String) -> Bool {
        guard let mm = majorMinor(version) else { return false }
        return testedVersions.contains { majorMinor($0) == mm }
    }

    // MARK: Reading

    private func getData(_ path: String) async throws -> Data {
        let reply = try await transport.get(path)
        if let e = t3HTTPStatusError(reply.status) { throw e }
        return reply.body
    }

    private func getJSON(_ path: String) async throws -> JSON {
        guard let j = try JSONSerialization.jsonObject(with: try await getData(path)) as? JSON else { throw T3Error.unexpected("T3 sent something other than an object for \(path)") }
        return j
    }

    private static let shellPath = "/api/orchestration/shell"

    private func shell() async throws -> JSON { try await getJSON(Self.shellPath) }

    private static func threadPath(_ id: String) -> String {
        var plain = CharacterSet.alphanumerics
        plain.insert(charactersIn: "-_.~")
        return "/api/orchestration/threads/\(id.addingPercentEncoding(withAllowedCharacters: plain) ?? id)"
    }

    private func thread(_ id: String, in shell: JSON) throws -> JSON {
        guard let t = (shell.arr("threads") + shell.arr("archivedThreads")).first(where: { $0.str("id") == id }) else { throw T3Error.unexpected("T3 has no thread \(id)") }
        return t
    }

    private func thread(_ id: String) async throws -> JSON { try thread(id, in: try await shell()) }

    private func projection(_ id: String) async throws -> JSON {
        guard let p = try await getJSON(Self.threadPath(id)).obj("projection") else { throw T3Error.unexpected("T3 sent thread \(id) without its projection") }
        return p
    }

    // MARK: Commands

    @discardableResult
    private func rpc(_ tag: String, _ payload: JSON) async throws -> Any? {
        let frame: JSON = ["_tag": "Request", "id": "1", "tag": tag, "payload": payload, "headers": [Any]()]
        let data = try JSONSerialization.data(withJSONObject: frame, options: .sortedKeys)
        return try T3Frames.result(try await transport.rpc(data), id: "1")
    }

    private func dispatch(_ type: String, _ thread: String, _ extra: JSON = [:]) async throws {
        var payload: JSON = ["type": type, "commandId": newID(), "threadId": thread]
        payload.merge(extra) { $1 }
        try await rpc("orchestration.dispatchCommand", payload)
    }

    /// The model selection T3 takes for a pick. `known`: options a thread already uses with this provider, for the effort key's name.
    private static func selection(_ pick: T3Pick, known: [JSON]) -> JSON {
        var sel: JSON = ["instanceId": pick.provider, "model": pick.model]
        if let effort = pick.effort?.trimmingCharacters(in: .whitespaces), !effort.isEmpty {
            let key = known.first { ($0.str("id") ?? "").range(of: "effort|variant", options: [.regularExpression, .caseInsensitive]) != nil }?.str("id")
                ?? effortKeys[pick.provider] ?? "effort"
            sel["options"] = [["id": key, "value": effort]]
        }
        return sel
    }

    private static func effort(of sel: JSON) -> String? {
        sel.arr("options").first { ($0.str("id") ?? "").range(of: "effort|variant", options: [.regularExpression, .caseInsensitive]) != nil }?.str("value")
    }

    /// Id, then folder, then title, then the one title that contains the words; several matches is an error, never a guess.
    private static func project(_ query: String, in all: [JSON]) throws -> JSON {
        let q = query.trimmingCharacters(in: .whitespaces)
        func norm(_ s: String) -> String { s.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ") }
        func path(_ s: String) -> String { var p = norm(s).replacingOccurrences(of: "\\", with: "/"); while p.count > 1, p.hasSuffix("/") { p.removeLast() }; return p }
        if let p = all.first(where: { $0.str("id") == q }) { return p }
        for match in [{ (p: JSON) in path(p.str("workspaceRoot") ?? "") == path(q) },
                      { (p: JSON) in norm(p.str("title") ?? "") == norm(q) },
                      { (p: JSON) in norm(p.str("title") ?? "").contains(norm(q)) }] {
            let hits = all.filter(match)
            if hits.count == 1 { return hits[0] }
            if hits.count > 1 { throw T3Error.unexpected("\(hits.count) T3 projects match \(q)") }
        }
        throw T3Error.unexpected("no T3 project matches \(q)")
    }

    public func start(_ start: T3Start) async throws -> String {
        let s = try await shell()
        let p = try Self.project(start.project, in: s.arr("projects"))
        guard let projectID = p.str("id") else { throw T3Error.unexpected("a T3 project has no id") }
        let seen = s.arr("threads").compactMap { $0.obj("modelSelection") }.first { $0.str("instanceId") == start.pick.provider }
        let workspace: JSON = start.worktree.map { ["type": "worktree", "baseRef": $0] } ?? ["type": "root"]
        let value = try await rpc("orchestration.launchThread", [
            "commandId": newID(), "creationSource": "web", "projectId": projectID, "title": start.title, "generateTitle": false,
            "modelSelection": Self.selection(start.pick, known: seen?.arr("options") ?? []),
            "runtimeMode": "full-access", "interactionMode": "default", "workspaceStrategy": workspace,
            "initialMessage": ["messageId": newID(), "text": start.prompt, "attachments": [Any]()] as JSON,
        ])
        guard let id = (value as? JSON)?.str("threadId"), !id.isEmpty else { throw T3Error.unexpected("T3 started a thread without saying its id") }
        // The dispatcher keys threads by the full id; T3 may answer with only the UUID.
        return id.hasPrefix("thread:") ? id : "thread:project:\(projectID):\(id)"
    }

    /// One `message.dispatch`. A running thread gets it after its current run, so it is never lost in a steer.
    public func send(_ thread: String, _ prompt: String) async throws {
        let t = try await self.thread(thread)
        let busy = t.str("activeRunId") != nil
        try await dispatch("message.dispatch", thread, [
            "createdBy": "user", "creationSource": "web", "messageId": newID(), "text": prompt, "attachments": [Any](),
            "dispatchMode": busy ? ["type": "queue_after_active"] : ["type": "start_immediately"],
        ])
    }

    public func status(_ thread: String) async throws -> T3Status {
        let t = try await self.thread(thread)
        let p = try await projection(thread)
        let open = p.arr("runtimeRequests").filter { r in
            (r["resolvedAt"] == nil || r["resolvedAt"] is NSNull)
                && (r.str("status") ?? "").range(of: "resolved|answered|cancel|expired|dismiss", options: [.regularExpression, .caseInsensitive]) == nil
        }
        let reply = p.arr("turnItems").last { $0.str("type") == "assistant_message" && !($0.str("text") ?? "").allSatisfy(\.isWhitespace) }
        let asks = (reply?.str("text") ?? "").range(of: #"\?\s*[*_`)]*\s*$"#, options: .regularExpression) != nil
        let lastError = t.obj("lastError").map { $0.str("message") ?? "error" } ?? t.str("lastError")
        let state = t.str("activeRunId") != nil ? "running"
            : !open.isEmpty || t.obj("pendingRuntimeRequest") != nil ? "waiting"
            : t["hasActionableProposedPlan"] as? Bool == true ? "plan-ready"
            : lastError != nil ? "error"
            : asks ? "asked-you" : "idle"
        if state == "error", let e = lastError, t.str("lastErrorClass") == "usage_limit" || JSRegex(DispatcherProviders.ranOutPattern, "i").test(e) { return .limit }
        let queued = Self.queued(p).count
        let at = (reply?.str("completedAt") ?? reply?.str("updatedAt")).flatMap(isoDate)
        return T3Status(state: state, queued: queued, lastReplyAt: at, lastError: lastError)
    }

    private static func queued(_ p: JSON) -> [JSON] { p.arr("runs").filter { $0.str("status") == "queued" } }

    /// The state `status` reads, before it is folded into a `T3Status`, and whether queued runs are held.
    public func status(thread: String) async throws -> T3ThreadStatus {
        let t = try await self.thread(thread)
        let p = try await projection(thread)
        let open = p.arr("runtimeRequests").contains { r in
            (r["resolvedAt"] == nil || r["resolvedAt"] is NSNull)
                && (r.str("status") ?? "").range(of: "resolved|answered|cancel|expired|dismiss", options: [.regularExpression, .caseInsensitive]) == nil
        }
        let lastError = t.obj("lastError").map { $0.str("message") ?? "error" } ?? t.str("lastError")
        let state = t.str("activeRunId") != nil ? "running"
            : open || t.obj("pendingRuntimeRequest") != nil ? "waiting"
            : t["hasActionableProposedPlan"] as? Bool == true ? "plan-ready"
            : lastError != nil ? "error" : "idle"
        let queued = Self.queued(p)
        return T3ThreadStatus(state: state, queued: queued.count, queueHeld: !queued.isEmpty && queued.allSatisfy { $0["queueHeld"] as? Bool == true })
    }

    /// The last message, when the assistant wrote it; "" when the last one is the user's.
    public func read(_ thread: String) async throws -> String {
        guard let snap = T3Snapshot(try await getData(Self.threadPath(thread))) else { throw T3Error.unexpected("T3 sent thread \(thread) in an unknown shape") }
        guard let last = snap.messages.last, !last.user else { return "" }
        return last.text
    }

    private struct Request {
        var id: String
        var kind: String
        var answerable: Bool
        var item: JSON?
        var isQuestion: Bool { kind == "user_input" }
        var text: String {
            if isQuestion { let q = item?.arr("questions").first; return q?.str("question") ?? q?.str("header") ?? kind }
            return item?.str("prompt") ?? item?.str("requestKind") ?? kind
        }
    }

    /// Requests still waiting for a person, oldest first, as T3's command-line tool lists them.
    private static func open(_ p: JSON) -> [Request] {
        p.arr("runtimeRequests").compactMap { r in
            guard r.str("status") == "pending", let id = r.str("id") else { return nil }
            let kind = r.str("kind") ?? "request"
            guard !skipKinds.contains(kind) else { return nil }
            let item = p.arr("turnItems").first { $0.str("requestId") == id && ["user_input_request", "approval_request"].contains($0.str("type") ?? "") }
            return Request(id: id, kind: kind, answerable: r.obj("responseCapability")?.str("type") != "not_resumable", item: item)
        }
    }

    public func pending(_ thread: String) async throws -> [T3Pending] {
        Self.open(try await projection(thread)).filter(\.answerable).map { T3Pending(id: $0.id, thread: thread, text: $0.text) }
    }

    /// Answers request `request` by its kind: a question takes the text (an option's label or value, or free text where allowed);
    /// an approval takes one of its own decisions, by name or label.
    public func answer(_ thread: String, request: String, text: String) async throws {
        guard let r = Self.open(try await projection(thread)).first(where: { $0.id == request }) else { throw T3Error.unexpected("no open request \(request) in \(thread)") }
        guard r.answerable else { throw T3Error.unexpected("request \(request) can't be answered any more") }
        let said = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if r.isQuestion {
            let questions = r.item?.arr("questions") ?? []
            guard !questions.isEmpty else { throw T3Error.unexpected("request \(request) has no readable questions") }
            var answers: JSON = [:]
            for q in questions {
                guard let qid = q.str("id") else { continue }
                let options = q.arr("options")
                let hit = options.first { $0.str("label") == said || $0.str("value") == said }
                    ?? options.first { $0.str("label")?.lowercased() == said.lowercased() || $0.str("value")?.lowercased() == said.lowercased() }
                let value: String
                if let hit { value = hit.str("value") ?? hit.str("label") ?? said }
                else if q["allowCustomAnswer"] as? Bool != false, !said.isEmpty { value = said }
                else { throw T3Error.unexpected("\(said) is not an option for \(qid)") }
                answers[qid] = q["multiSelect"] as? Bool == true && r.item?.str("responseMode") != "message" ? [value] : value
            }
            try await dispatch("runtime-request.respond", thread, ["requestId": r.id, "answers": answers])
        } else {
            let given = r.item?.arr("options") ?? []
            let options: [JSON] = given.isEmpty ? [["decision": "accept", "label": "Allow"], ["decision": "decline", "label": "Deny"]] : given
            guard let decision = options.first(where: { $0.str("decision") == said })?.str("decision")
                ?? options.first(where: { $0.str("label")?.lowercased() == said.lowercased() })?.str("decision")
            else { throw T3Error.unexpected("\(said) is not a decision for request \(request)") }
            try await dispatch("runtime-request.respond", thread, ["requestId": r.id, "decision": decision])
        }
    }

    /// Interrupts the running run and holds the queue; T3 also stops the run's sub-tasks. Nothing running: nothing sent.
    public func stop(_ thread: String) async throws { try await stop(thread, reason: "Cherry Flow stop") }

    public func stop(_ thread: String, reason: String) async throws {
        guard let run = try await self.thread(thread).str("activeRunId") else { return }
        try await dispatch("run.interrupt", thread, ["runId": run, "reason": reason, "holdQueue": true])
    }

    /// Best effort and never throws: interrupt the run, cancel the queue, mark the thread settled.
    public func settle(_ thread: String) async throws {
        if let run = (try? await self.thread(thread))?.str("activeRunId") {
            try? await dispatch("run.interrupt", thread, ["runId": run, "reason": "Cherry Flow settle", "holdQueue": true])
        }
        if let p = try? await projection(thread) {
            for run in p.arr("runs") where run.str("status") == "queued" {
                if let id = run.str("id") { try? await dispatch("queued-run.cancel", thread, ["runId": id]) }
            }
        }
        try? await dispatch("thread.settle", thread)
    }

    public func limits() async throws -> [T3Limit] {
        try await shell().arr("threads").compactMap { t in
            guard t.str("status") == "failed", t.str("lastErrorClass") == "usage_limit", let id = t.str("id") else { return nil }
            return T3Limit(thread: id, resetAt: t.str("usageLimitResetAt").flatMap(isoDate))
        }
    }

    /// Same provider: `thread.model-selection.set`; another provider: `provider.switch`.
    public func switchModel(_ thread: String, to pick: T3Pick) async throws {
        let t = try await self.thread(thread)
        let current = t.obj("modelSelection") ?? [:]
        let provider = t.str("providerInstanceId") ?? current.str("instanceId")
        let same = provider == pick.provider
        let sel = Self.selection(pick, known: current.str("instanceId") == pick.provider ? current.arr("options") : [])
        try await dispatch(same ? "thread.model-selection.set" : "provider.switch", thread, ["modelSelection": sel])
    }

    public func models(_ thread: String) async throws -> T3Pick {
        guard let sel = try await self.thread(thread).obj("modelSelection"), let provider = sel.str("instanceId"), let model = sel.str("model") else {
            throw T3Error.unexpected("T3 shows no model for \(thread)")
        }
        return T3Pick(provider: provider, model: model, effort: Self.effort(of: sel))
    }

    /// Every model T3 has run, by provider, as T3's command-line tool lists them.
    public func availableModels() async throws -> [String: [String]] {
        var out: [String: Set<String>] = [:]
        for sel in try await shell().arr("threads").compactMap({ $0.obj("modelSelection") }) {
            if let provider = sel.str("instanceId"), let model = sel.str("model") { out[provider, default: []].insert(model) }
        }
        return out.mapValues { $0.sorted() }
    }

    public func projects() async throws -> [T3Project] {
        try await shell().arr("projects").compactMap { p in
            guard let id = p.str("id") else { return nil }
            return T3Project(id: id, title: p.str("title") ?? "", path: p.str("workspaceRoot") ?? "")
        }
    }

    /// `.ok` only for a tested major.minor and a shell this client can read.
    public func selfTest() async -> T3Health {
        let data: Data
        do { data = try await getData(Self.shellPath) } catch { return .unreachable((error as? T3Error)?.message ?? error.localizedDescription) }
        let version = serverVersion ?? ""
        let shellKnown = (try? decodeShell(data)) != nil && ((try? JSONSerialization.jsonObject(with: data)) as? JSON)?["projects"] is [Any]
        return Self.supports(version) && shellKnown ? .ok(version) : .unsupported(version)
    }
}
