import Foundation

public enum ThreadEngine: Equatable, Sendable {
    case native, t3
}

public func threadEngine(_ id: String) -> ThreadEngine {
    id.hasPrefix("cf-") ? .native : .t3
}

public struct NativeThreadStatus: Decodable, Sendable {
    public let state: String
    public let settled: Bool
    public let lastError: String?
}

public struct ThreadModel: Decodable, Equatable, Sendable {
    public let provider: String
    public let model: String
}

public protocol NativeThreadClient: Sendable {
    func send(_ thread: String, text: String) async throws
    func stop(_ thread: String) async throws
    func status(_ thread: String) async throws -> NativeThreadStatus
    func settle(_ thread: String) async throws
    func model(_ thread: String) async throws -> ThreadModel
}

public struct ThreadRouteProblem: Error, Equatable, CustomStringConvertible, Sendable {
    public let message: String
    public var description: String { message }
}

public struct SocketNativeThreadClient: NativeThreadClient {
    typealias Request = @Sendable (String, String, Data?) async -> (status: Int, data: Data)?
    private let request: Request

    public init(store: CardStore) {
        self.init { method, target, body in
            guard case .cherry(let socket) = store else { return nil }
            return await Task.detached {
                agentHTTP(socket: socket, method: method, target: target, headers: ["Content-Type": "application/json"], body: body)
            }.value
        }
    }

    init(request: @escaping Request) {
        self.request = request
    }

    public func send(_ thread: String, text: String) async throws {
        let body = try JSONEncoder().encode(["text": text])
        _ = try await call("POST", thread, suffix: "/send", body: body)
    }

    public func stop(_ thread: String) async throws {
        _ = try await call("POST", thread, suffix: "/stop")
    }

    public func status(_ thread: String) async throws -> NativeThreadStatus {
        try await decode(NativeThreadStatus.self, thread)
    }

    public func settle(_ thread: String) async throws {
        _ = try await call("POST", thread, suffix: "/settle")
    }

    public func model(_ thread: String) async throws -> ThreadModel {
        try await decode(ThreadModel.self, thread, suffix: "?model=1")
    }

    private func decode<T: Decodable>(_ type: T.Type, _ thread: String, suffix: String = "") async throws -> T {
        let data = try await call("GET", thread, suffix: suffix)
        guard let value = try? JSONDecoder().decode(type, from: data) else {
            throw ThreadRouteProblem(message: coreText("CherryAgent returned an invalid session response.", table: "MarkDelivered"))
        }
        return value
    }

    private func call(_ method: String, _ thread: String, suffix: String, body: Data? = nil) async throws -> Data {
        struct AgentError: Decodable { let error: String }
        let segment = thread.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
        guard let reply = await request(method, "/agent/sessions/\(segment)\(suffix)", body) else {
            throw ThreadRouteProblem(message: coreText("CherryAgent did not answer. Is it running?", table: "AppMessages"))
        }
        guard (200..<300).contains(reply.status) else {
            let error = try? JSONDecoder().decode(AgentError.self, from: reply.data)
            throw ThreadRouteProblem(message: error?.error ?? coreText("CherryAgent answered with error %lld.", table: "AppMessages", Int64(reply.status)))
        }
        return reply.data
    }
}

public enum ThreadAction: Sendable {
    case send(String), stop, status, settle, model
}

public enum ThreadActionResult: Equatable, Sendable {
    case done
    case status(stopped: Bool, reason: String?)
    case model(ThreadModel?)
}

public struct T3ThreadCommand: Sendable {
    let node: String
    let t3ctl: String

    public init(node: String, t3ctl: String) {
        self.node = node
        self.t3ctl = t3ctl
    }
}

public func threadAction(
    _ action: ThreadAction, thread: String, native: any NativeThreadClient, runner: any CommandRunner, t3: T3ThreadCommand?
) async throws -> ThreadActionResult {
    switch threadEngine(thread) {
    case .native:
        switch action {
        case .send(let text): try await native.send(thread, text: text)
        case .stop: try await native.stop(thread)
        case .settle: try await native.settle(thread)
        case .status:
            let status = try await native.status(thread)
            if status.state == "idle" || status.settled { return .status(stopped: true, reason: nil) }
            let reason = status.lastError ?? coreText("CherryAgent reports the builder state as %@.", table: "MarkDelivered", status.state)
            return .status(stopped: false, reason: reason)
        case .model: return .model(try await native.model(thread))
        }
        return .done
    case .t3:
        guard let t3 else {
            let message = if case .send = action {
                coreText("t3ctl or node was not found, so the builder could not be told.", table: "SendBack")
            } else {
                coreText("t3ctl or node was not found.", table: "MarkDelivered")
            }
            throw ThreadRouteProblem(message: message)
        }
        return try await Task.detached { try runT3ThreadAction(action, thread: thread, runner: runner, t3: t3) }.value
    }
}

private func runT3ThreadAction(
    _ action: ThreadAction, thread: String, runner: any CommandRunner, t3: T3ThreadCommand
) throws -> ThreadActionResult {
    func run(_ args: [String]) throws -> String {
        let result = runner.run([t3.node] + args, in: URL(fileURLWithPath: FileManager.default.currentDirectoryPath))
        guard result.status == 0 else {
            let line = result.err.split(whereSeparator: \.isNewline).first.map(String.init)
            let message = line ?? coreText("t3ctl failed", table: "AppMessages")
            throw ThreadRouteProblem(message: String(message.prefix(200)))
        }
        return result.out
    }

    switch action {
    case .send(let text):
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("cherry-flow-\(UUID().uuidString).md")
        guard FileManager.default.createFile(atPath: file.path, contents: Data(text.utf8), attributes: [.posixPermissions: 0o600]) else {
            throw ThreadRouteProblem(message: coreText("The question could not be written to a file", table: "AppMessages"))
        }
        defer { try? FileManager.default.removeItem(at: file) }
        _ = try run(builderSendArgs(t3ctl: t3.t3ctl, thread: thread, promptFile: file.path))
    case .stop:
        _ = try run(builderStopArgs(t3ctl: t3.t3ctl, thread: thread))
    case .status:
        let output = try run(builderStatusArgs(t3ctl: t3.t3ctl, thread: thread))
        return .status(stopped: builderStopped(statusJSON: output), reason: nil)
    case .settle:
        _ = try run([t3.t3ctl, "settle", "--thread", thread])
    case .model:
        let output = try run([t3.t3ctl, "model", "--thread", thread])
        guard let selection = ChatBuilderModel(thread: thread, output: output)?.selection,
              let separator = selection.firstIndex(of: "/") else { return .model(nil) }
        return .model(ThreadModel(provider: String(selection[..<separator]), model: String(selection[selection.index(after: separator)...])))
    }
    return .done
}

/// The card can move only after the engine confirms the builder has stopped.
public func stopAndConfirmThread(
    _ thread: String, native: any NativeThreadClient, runner: any CommandRunner, t3: T3ThreadCommand?, attempts: Int = 5
) async throws -> Bool {
    _ = try await threadAction(.stop, thread: thread, native: native, runner: runner, t3: t3)
    var reason: String?
    for attempt in 0..<attempts {
        if attempt > 0 { try await Task.sleep(for: .seconds(1)) }
        do {
            if case .status(let stopped, let detail) = try await threadAction(.status, thread: thread, native: native, runner: runner, t3: t3) {
                if stopped { return true }
                reason = detail
            }
        } catch {
            if threadEngine(thread) == .native { reason = "\(error)" }
        }
    }
    if let reason { throw ThreadRouteProblem(message: reason) }
    return false
}
