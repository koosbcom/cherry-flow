import Foundation

// CF-376: the app and its background agent must be the same version before the app writes through the agent (S5).
// Reads stay allowed when they differ (decided 2026-12-17); only writes are refused, here and nowhere else.

public enum AgentVersionState: Equatable, Sendable {
    case match
    case mismatch(app: String, agent: String)
    /// Nothing answered on the socket: the agent is not installed or not running.
    case missing
}

/// Compares the app's version with what the agent's `/health` reported. Nil means the agent did not answer.
public func agentVersionCheck(app: String, agent: String?) -> AgentVersionState {
    guard let agent else { return .missing }
    let a = app.trimmingCharacters(in: .whitespacesAndNewlines), b = agent.trimmingCharacters(in: .whitespacesAndNewlines)
    return a == b ? .match : .mismatch(app: a, agent: b)
}

/// The `version` in `/health`'s reply, nil when it has none (an agent older than CF-365).
public func agentHealthVersion(_ data: Data) -> String? {
    struct Health: Decodable { var version: String? }
    guard let v = (try? JSONDecoder().decode(Health.self, from: data))?.version?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty else { return nil }
    return v
}

/// What the app shows while the versions differ.
public func agentMismatchText(app: String, agent: String) -> String {
    coreText("Cherry Flow's background agent is version %@; this app is %@. Run the installer from Settings ▸ Agent.", table: "Agent", agent, app)
}

/// Sent with every write: CherryAgent refuses the write with `agentWriteRefusedStatus` when it is another version.
public let agentAppVersionHeader = "X-Cherry-App-Version"

/// The status `Web.load` returns for a refused write, with `{"error": <text>}`. 426 is HTTP's "upgrade required".
public let agentWriteRefusedStatus = 426

/// The last lines of `cherry-agent install` or `uninstall`, for the Agent tab.
public func agentInstallSummary(_ output: String, lines: Int = 3) -> String {
    output.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.suffix(lines).joined(separator: "\n")
}

public enum AgentGateReply: Equatable, Sendable {
    case answered(status: Int, data: Data)
    /// Nothing answered on the socket.
    case silent
    /// Refused before it left the app; the text says why.
    case refused(AgentVersionState, String)
}

/// The one way the app reaches CherryAgent's socket. A write (anything but GET) is sent only after `/health` reports this
/// app's version; a read is sent as it is.
public struct AgentWriteGate {
    public typealias Transport = (AgentRequest) -> (status: Int, data: Data)?

    public let app: String
    let transport: Transport

    public init(app: String = appVersion, transport: @escaping Transport) {
        self.app = app
        self.transport = transport
    }

    /// On the agent's Unix socket. Blocking: call it off the main thread.
    public init(socket: String, app: String = appVersion, timeout: Int = 20) {
        self.init(app: app) { r in
            agentHTTP(socket: socket, method: r.method, target: r.target, headers: r.headers,
                      body: r.body.isEmpty && r.method == "GET" ? nil : r.body, timeout: timeout)
        }
    }

    /// `GET /health`. An agent that answers without a version is older than this app.
    public func versionState() -> AgentVersionState {
        guard let reply = transport(AgentRequest(method: "GET", target: "/health", headers: ["Accept": "application/json", "X-Cherry-Client": cherryFlowStoreMarker], body: Data())),
              reply.status == 200 else { return .missing }
        return agentVersionCheck(app: app, agent: agentHealthVersion(reply.data) ?? coreText("unknown", table: "Agent"))
    }

    /// A write leaves only after `/health` confirmed this app's version, and carries `X-Cherry-App-Version` so the agent that
    /// receives it refuses it too when it is another version (one swapped in after the check). With no confirmed version
    /// (no answer, or an error from /health) the write is not sent and comes back as `.silent`.
    public func send(_ route: AgentRequest) -> AgentGateReply {
        guard route.method != "GET" else { return transport(route).map { .answered(status: $0.status, data: $0.data) } ?? .silent }
        switch versionState() {
        case .mismatch(let a, let b): return .refused(.mismatch(app: a, agent: b), agentMismatchText(app: a, agent: b))
        case .missing: return .silent
        case .match: break
        }
        var stamped = route
        stamped.headers[agentAppVersionHeader] = app
        guard let reply = transport(stamped) else { return .silent }
        if reply.status == agentWriteRefusedStatus, let agent = agentHealthVersion(reply.data), agent != app {
            return .refused(.mismatch(app: app, agent: agent), agentMismatchText(app: app, agent: agent))
        }
        return .answered(status: reply.status, data: reply.data)
    }
}
