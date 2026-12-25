import Foundation

public struct AgentStartRequest: Encodable, Equatable, Sendable {
    public let role: ModelRole
    public let title: String
    public var cwd: URL?
    public let provider: String
    public let model: String?
    public let effort: Effort?
    public let access: AgentAccess
    public let prompt: String
    public let card: String?

    public init(role: ModelRole, title: String, cwd: URL?, pick: ModelPick, access: AgentAccess, prompt: String, card: String? = nil) {
        self.role = role
        self.title = title
        self.cwd = cwd
        provider = pick.provider
        let resolved = resolveModelID(pick)
        model = resolved == "default" ? nil : resolved
        effort = pick.effort
        self.access = access
        self.prompt = prompt
        self.card = card
    }

    private enum CodingKeys: CodingKey { case role, title, cwd, provider, model, effort, access, prompt, card }

    public func encode(to encoder: any Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(role, forKey: .role)
        try fields.encode(title, forKey: .title)
        try fields.encodeIfPresent(cwd?.path, forKey: .cwd)
        try fields.encode(provider, forKey: .provider)
        try fields.encodeIfPresent(model, forKey: .model)
        try fields.encodeIfPresent(effort, forKey: .effort)
        try fields.encode(access == .full ? "full" : "readOnly", forKey: .access)
        try fields.encode(prompt, forKey: .prompt)
        try fields.encodeIfPresent(card, forKey: .card)
    }
}

public struct HelperSessionStatus: Decodable, Equatable, Sendable {
    public let state: String
    public let lastError: String?

    public init(state: String, lastError: String? = nil) {
        self.state = state
        self.lastError = lastError
    }
}

public protocol AgentSessionClient: Sendable {
    func start(_ request: AgentStartRequest) async throws -> String
    func status(_ thread: String) async throws -> HelperSessionStatus
    func last(_ thread: String) async throws -> String?
}

public struct HelperSessionError: LocalizedError, CustomStringConvertible, Equatable, Sendable {
    public let description: String
    public var errorDescription: String? { description }

    public init(_ description: String) { self.description = description }
}

/// The agent owns these directories after start so cleanup also runs when the app has stopped waiting.
public enum HelperSessionDirectory {
    private static let prefix = "cherry-flow-helper-"

    static func create() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(prefix + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return url
    }

    public static func owns(_ url: URL) -> Bool {
        let name = url.lastPathComponent
        return url.deletingLastPathComponent().resolvingSymlinksInPath().path == FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path
            && name.hasPrefix(prefix) && UUID(uuidString: String(name.dropFirst(prefix.count))) != nil
    }
}

public func startHelperSession(_ request: AgentStartRequest, client: any AgentSessionClient) async throws -> String {
    try Task.checkCancellation()
    guard request.cwd == nil else { return try await client.start(request) }
    guard request.access == .readOnly else {
        throw HelperSessionError(coreText("The task needs a local repository folder.", table: "AppMessages"))
    }
    var prepared = request
    let directory = try HelperSessionDirectory.create()
    prepared.cwd = directory
    do {
        return try await client.start(prepared)
    } catch {
        try? FileManager.default.removeItem(at: directory)
        throw error
    }
}

public struct HelperAnswerClock: Sendable {
    public let now: @Sendable () async -> TimeInterval
    public let sleep: @Sendable (TimeInterval) async throws -> Void

    public init(now: @escaping @Sendable () async -> TimeInterval, sleep: @escaping @Sendable (TimeInterval) async throws -> Void) {
        self.now = now
        self.sleep = sleep
    }

    public static let continuous = Self(now: { ProcessInfo.processInfo.systemUptime }, sleep: { try await Task.sleep(for: .seconds($0)) })
}

public func awaitHelperAnswer(
    client: any AgentSessionClient, thread: String, timeout: TimeInterval = 1800, clock: HelperAnswerClock = .continuous,
    onStatus: (@Sendable (HelperSessionStatus) async -> Void)? = nil
) async throws -> String {
    let deadline = await clock.now() + timeout
    while await clock.now() < deadline {
        try Task.checkCancellation()
        let status = try await client.status(thread)
        await onStatus?(status)
        switch status.state {
        case "idle":
            guard let answer = try await client.last(thread), !answer.allSatisfy(\.isWhitespace) else {
                throw HelperSessionError(coreText("The helper gave no answer.", table: "AppMessages"))
            }
            return answer
        case "waiting":
            // Nobody sees a helper's own question. Hand back what it wrote, so the caller's one repair request reaches it.
            return try await client.last(thread) ?? ""
        case "error":
            throw HelperSessionError(status.lastError ?? coreText("The helper stopped before it answered.", table: "AppMessages"))
        default:
            let remaining = deadline - (await clock.now())
            if remaining > 0 { try await clock.sleep(min(4, remaining)) }
        }
    }
    throw HelperSessionError(coreText("The helper did not answer in time.", table: "AppMessages"))
}

public struct SocketAgentSessionClient: AgentSessionClient {
    private static let sessions = "/agent/sessions"
    private let socket: String

    public init(socket: String) { self.socket = socket }

    public func start(_ request: AgentStartRequest) async throws -> String {
        struct Started: Decodable { let thread: String }
        let reply: Started = try await call("POST", Self.sessions, body: JSONEncoder().encode(request))
        return reply.thread
    }

    public func status(_ thread: String) async throws -> HelperSessionStatus {
        try await call("GET", target(thread))
    }

    public func last(_ thread: String) async throws -> String? {
        let event: Event? = try await call("GET", target(thread) + "/last?assistant=1&current=1")
        return event?.text
    }

    public func send(_ text: String, to thread: String) async throws {
        struct Message: Encodable { let text: String }
        struct Sent: Decodable { let ok: Bool }
        let _: Sent = try await call("POST", target(thread) + "/send", body: JSONEncoder().encode(Message(text: text)))
    }

    public func talk(_ thread: String, options: [String] = []) async throws -> HelperTalk {
        let address = try target(thread)
        let status = try await status(thread)
        let events: [Event] = try await call("GET", address + "/events")
        // A helper waiting on its own question has finished its turn.
        let state = status.state == "waiting" ? "idle" : status.state
        var messages: [(user: Bool, text: String)] = []
        var runs: [String] = []
        for event in events {
            guard let text = event.text else { continue }
            switch event.type {
            case "user":
                messages.append((true, text))
                runs.append("idle")
            case "text", "turnEnded":
                if !text.isEmpty { messages.append((false, text)) }
            default: break
            }
        }
        if !runs.isEmpty { runs[runs.count - 1] = state }
        var talk = decodeTalk(messages: messages, runs: runs, hitQuota: status.lastError.map(isQuotaProblem) == true, options: options)
        if status.state == "error" { talk.problem = status.lastError ?? coreText("The helper stopped before it answered.", table: "AppMessages") }
        if state == "idle", talk.problem != nil { talk.problem = coreText("The helper gave no answer.", table: "AppMessages") }
        return talk
    }

    private struct Event: Decodable { let type: String; let text: String? }

    private func target(_ thread: String) throws -> String {
        guard thread.hasPrefix("cf-"), thread.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }) else {
            throw HelperSessionError(coreText("This helper session is no longer available. Start a new one.", table: "AppMessages"))
        }
        return Self.sessions + "/" + thread
    }

    private func call<Value: Decodable>(_ method: String, _ target: String, body: Data? = nil) async throws -> Value {
        let reply = await Task.detached { agentHTTP(socket: socket, method: method, target: target, body: body) }.value
        guard let reply else { throw HelperSessionError(coreText("CherryAgent did not answer. Is it running?", table: "AppMessages")) }
        let decoder = JSONDecoder()
        guard reply.status == 200 else {
            throw HelperSessionError((try? decoder.decode(SocketFailure.self, from: reply.data))?.error
                ?? coreText("CherryAgent answered with error %lld.", table: "AppMessages", Int64(reply.status)))
        }
        guard let value = try? decoder.decode(Value.self, from: reply.data) else {
            throw HelperSessionError(coreText("CherryAgent sent an unreadable session response.", table: "AppMessages"))
        }
        return value
    }

    private struct SocketFailure: Decodable { let error: String }
}
