import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// CherryAgent reached over HTTP instead of its Unix socket: the iPad sends the requests `agentRoute` builds, unchanged,
/// with a bearer token. Only https bases, so the app needs no ATS exception.
public struct RemoteAgent: Sendable {
    public enum Health: Equatable, Sendable { case ok, unauthorized, unreachable, unexpected(Int) }

    public let base: URL
    let token: String
    let session: URLSession

    /// Nil unless `base` is an https URL with a host.
    public init?(base: URL, token: String, session: URLSession = .shared) {
        guard base.scheme?.lowercased() == "https", base.host?.isEmpty == false else { return nil }
        self.init(checked: base, token: token, session: session)
    }

    /// Plain HTTP to the agent's loopback listener, for tests on the Mac only. Takes `http://127.0.0.1:<port>` and nothing else;
    /// the iPad app never calls it.
    public init?(loopbackForTesting base: URL, token: String, session: URLSession = .shared) {
        guard base.scheme?.lowercased() == "http", base.host == "127.0.0.1", base.port != nil, base.user == nil, base.password == nil,
              base.query == nil, base.fragment == nil, base.path.isEmpty || base.path == "/" else { return nil }
        self.init(checked: base, token: token, session: session)
    }

    private init(checked base: URL, token: String, session: URLSession) {
        self.base = base; self.token = token; self.session = session
    }

    /// One request to the agent. Status is nil when nothing answered.
    public func send(_ route: AgentRequest) async -> (status: Int?, data: Data) {
        let root = base.absoluteString.hasSuffix("/") ? String(base.absoluteString.dropLast()) : base.absoluteString
        guard let url = URL(string: root + (route.target.hasPrefix("/") ? route.target : "/" + route.target)) else { return (nil, Data()) }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.httpMethod = route.method
        for (k, v) in route.headers { request.setValue(v, forHTTPHeaderField: k) }
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue(cherryFlowStoreMarker, forHTTPHeaderField: "X-Cherry-Client")
        if !route.body.isEmpty { request.httpBody = route.body }
        guard let (data, response) = try? await session.data(for: request) else { return (nil, Data()) }
        return ((response as? HTTPURLResponse)?.statusCode, data)
    }

    /// `GET /health`, the one call that changes nothing.
    public func check() async -> Health {
        let (status, _) = await send(AgentRequest(method: "GET", target: "/health", headers: ["Accept": "application/json"], body: Data()))
        switch status {
        case nil: return .unreachable
        case 200?: return .ok
        case 401?: return .unauthorized
        case let other?: return .unexpected(other)
        }
    }
}
