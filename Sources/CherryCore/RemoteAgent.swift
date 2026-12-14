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

    /// Nil unless `base` is an https URL with a host, and no user, query or fragment that a route could not be added to.
    public init?(base: URL, token: String, session: URLSession = .shared) {
        guard base.scheme?.lowercased() == "https", base.host?.isEmpty == false,
              let c = URLComponents(url: base, resolvingAgainstBaseURL: false),
              c.user == nil, c.password == nil, c.query == nil, c.fragment == nil else { return nil }
        self.init(checked: base, token: token, session: session)
    }

    /// Plain HTTP to the agent's loopback listener, for tests on the Mac only. Takes `http://127.0.0.1:<port>` and nothing else;
    /// the iPad app never calls it.
    public init?(loopbackForTesting base: URL, token: String, session: URLSession = .shared) {
        guard base.scheme?.lowercased() == "http", let c = URLComponents(url: base, resolvingAgainstBaseURL: false),
              c.host == "127.0.0.1", let port = c.port, (1...65535).contains(port), c.user == nil, c.password == nil,
              c.query == nil, c.fragment == nil, c.percentEncodedPath.isEmpty || c.percentEncodedPath == "/" else { return nil }
        self.init(checked: base, token: token, session: session)
    }

    /// The caller's configuration on a session of its own whose delegate refuses redirects. A session-level delegate, because
    /// Linux's FoundationNetworking ignores one given per task.
    private init(checked base: URL, token: String, session: URLSession) {
        self.base = base; self.token = token
        self.session = URLSession(configuration: session.configuration, delegate: NoRedirects(), delegateQueue: nil)
    }

    /// One request to the agent. Status is nil when nothing answered.
    public func send(_ route: AgentRequest) async -> (status: Int?, data: Data) {
        guard let url = url(for: route.target) else { return (nil, Data()) }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.httpMethod = route.method
        for (k, v) in route.headers { request.setValue(v, forHTTPHeaderField: k) }
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue(cherryFlowStoreMarker, forHTTPHeaderField: "X-Cherry-Client")
        if !route.body.isEmpty { request.httpBody = route.body }
        // A redirect is answered as it came: the token never follows it to another endpoint.
        guard let (data, response) = try? await session.data(for: request) else { return (nil, Data()) }
        return ((response as? HTTPURLResponse)?.statusCode, data)
    }

    /// The base's path followed by the target's path, and the target's query.
    func url(for target: String) -> URL? {
        guard var c = URLComponents(url: base, resolvingAgainstBaseURL: false),
              let t = URLComponents(string: target.hasPrefix("/") ? target : "/" + target) else { return nil }
        let prefix = c.percentEncodedPath.hasSuffix("/") ? String(c.percentEncodedPath.dropLast()) : c.percentEncodedPath
        c.percentEncodedPath = prefix + t.percentEncodedPath
        c.percentEncodedQuery = t.percentEncodedQuery
        return c.url
    }

    /// Whether both are the same pairing's agent: `Connection` keeps one per pairing, so a new pairing never is.
    public func isSame(as other: RemoteAgent) -> Bool { session === other.session }

    /// Lets requests already sent finish, then frees the session. Call it when this agent is no longer used.
    public func invalidate() { session.finishTasksAndInvalidate() }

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

private final class NoRedirects: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
