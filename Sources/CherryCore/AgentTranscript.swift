import Foundation

/// An event as returned by the CherryAgent socket.
public struct AgentChatEvent: Decodable, Sendable {
    public let seq: Int64
    public let type: String
    public let text: String?
    public let json: String
}

public struct AgentTranscript: Sendable {
    public struct Line: Equatable, Identifiable, Sendable {
        public enum Content: Equatable, Sendable {
            case message(String)
            case tool(name: String?, summary: String?)
            case question(String, options: [String])
            case answer(String)
            case turnEnded(String?)
            case error(String)
        }

        public let id: Int64
        public var content: Content
    }

    private struct Payload: Decodable {
        let name: String?
        let options: [String]?
        let isError: Bool?
    }

    public private(set) var lines: [Line] = []
    public private(set) var cursor: Int64 = 0
    private var turnText = ""
    private var joinsText = false

    public init() {}

    /// The socket returns events in sequence order. Keep line IDs stable across polling batches.
    public mutating func append(_ events: [AgentChatEvent]) {
        for event in events where event.seq > cursor {
            cursor = event.seq
            if event.type == "text", let text = event.text {
                appendText(text, at: event.seq)
            } else if let content = content(for: event) {
                lines.append(Line(id: event.seq, content: content))
                joinsText = false
            }
            if ["turnEnded", "error", "quota", "user"].contains(event.type) {
                turnText = ""
                joinsText = false
            }
        }
    }

    private mutating func appendText(_ text: String, at seq: Int64) {
        turnText += text
        if joinsText, case .message(let current)? = lines.last?.content {
            lines[lines.count - 1].content = .message(current + text)
        } else {
            // The blank line between two messages is not shown when a tool call already separates them.
            lines.append(Line(id: seq, content: .message(String(text.drop { $0.isNewline }))))
        }
        joinsText = true
    }

    private func content(for event: AgentChatEvent) -> Line.Content? {
        let payload = try? JSONDecoder().decode(Payload.self, from: Data(event.json.utf8))
        switch event.type {
        case "tool":
            return .tool(name: payload?.name, summary: event.text)
        case "question":
            return event.text.map { .question($0, options: payload?.options ?? []) }
        case "answer":
            return event.text.map(Line.Content.answer)
        case "turnEnded":
            if payload?.isError == true { return .error(event.text ?? "") }
            // Some drivers repeat the streamed text in their final result.
            return .turnEnded(event.text.flatMap { $0.isEmpty || turnText.hasSuffix($0) ? nil : $0 })
        case "error":
            return .error(event.text ?? "")
        default:
            return nil
        }
    }
}

public struct AgentChatControls: Sendable {
    public let canAnswer: Bool
    public let canStop: Bool

    public init(state: String, hasPending: Bool) {
        canAnswer = hasPending
        canStop = state == "running" || state == "waiting"
    }
}

public struct AgentChatSession: Decodable, Sendable {
    public struct Status: Decodable, Sendable {
        public let state: String
        public let settled: Bool
        public let pendingRequests: Int

        public var isActive: Bool { AgentChatControls(state: state, hasPending: false).canStop }
    }

    public let id: String
    public let role: String
    public let status: Status
}

public struct AgentChatRequest: Decodable, Sendable {
    public struct Question: Decodable, Sendable {
        public let question: String
        public let options: [String]
    }

    public struct Approval: Decodable, Sendable {
        public let prompt: String
    }

    public let requestId: String
    public let questions: [Question]
    public let approval: Approval?
}

public struct AgentChatClient {
    public typealias Call = (_ method: String, _ target: String, _ body: Data?) -> (status: Int, data: Data)?
    private let call: Call

    public init(call: @escaping Call) { self.call = call }

    public init(socket: String) {
        self.init { method, target, body in
            var headers = ["Accept": "application/json", "X-Cherry-Client": cherryFlowStoreMarker]
            if method == "POST" {
                headers["X-Cherry-Author"] = "user"
                headers["Content-Type"] = "application/json"
            }
            return agentHTTP(socket: socket, method: method, target: target, headers: headers, body: body, timeout: 5)
        }
    }

    public func sessions(card: String) throws -> [AgentChatSession] {
        try get("/agent/sessions?card=\(strict(card))")
    }

    public func events(session: String, since: Int64) throws -> [AgentChatEvent] {
        try get(path(session, "events?since=\(since)"))
    }

    public func pending(session: String) throws -> [AgentChatRequest] {
        try get(path(session, "pending"))
    }

    public func limits() throws -> [String: Date] {
        struct Limit: Decodable {
            let provider: String
            let resetAt: String
        }
        let limits: [Limit] = try get("/agent/limits")
        let formatter = ISO8601DateFormatter()
        var dates: [String: Date] = [:]
        for limit in limits {
            if let date = formatter.date(from: limit.resetAt) {
                dates[limit.provider] = max(dates[limit.provider] ?? .distantPast, date)
            }
        }
        return dates
    }

    public func answer(session: String, request: AgentChatRequest, text: String) throws {
        let body = try JSONEncoder().encode(["requestId": request.requestId, "text": text])
        _ = try send("POST", path(session, "answer"), body)
    }

    public func stop(session: String) throws {
        _ = try send("POST", path(session, "stop"), nil)
    }

    private func path(_ session: String, _ action: String) -> String {
        "/agent/sessions/\(strict(session))/\(action)"
    }

    private func get<Value: Decodable>(_ target: String) throws -> Value {
        try JSONDecoder().decode(Value.self, from: send("GET", target, nil))
    }

    private func send(_ method: String, _ target: String, _ body: Data?) throws -> Data {
        try Task.checkCancellation()
        guard let reply = call(method, target, body), (200..<300).contains(reply.status) else {
            throw RequestFailed()
        }
        return reply.data
    }

    private struct RequestFailed: Error {}
}
