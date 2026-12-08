import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public struct T3Thread: Equatable, Sendable {
    public var id: String
    public var updatedAt: Date
    public var active: Bool
    public init(id: String, updatedAt: Date, active: Bool) { self.id = id; self.updatedAt = updatedAt; self.active = active }
}

public struct T3Activity: Equatable, Sendable {
    public var threads: [String: T3Thread]
    public init(_ threads: [T3Thread] = []) { self.threads = Dictionary(threads.map { ($0.id, $0) }, uniquingKeysWith: { $1 }) }
}

public enum T3SelfTest: Error, Equatable { case missing(String) }

/// `server-runtime.json` in T3's data folder says where the local server listens.
public func t3BaseURL(runtimeJSON: Data) throws -> URL {
    struct Runtime: Decodable { var host: String?; var port: Int }
    let r = try JSONDecoder().decode(Runtime.self, from: runtimeJSON)
    var host = r.host ?? ""
    if ["", "0.0.0.0", "::"].contains(host) { host = "127.0.0.1" } else if host.contains(":") { host = "[\(host)]" }
    guard let url = URL(string: "http://\(host):\(r.port)") else { throw T3SelfTest.missing("host") }
    return url
}

public func t3ShellRequest(base: URL, token: String) -> URLRequest {
    var r = URLRequest(url: base.appendingPathComponent("api/orchestration/shell"))
    r.httpMethod = "GET"
    r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    r.setValue("2", forHTTPHeaderField: "x-t3-orchestration-protocol")
    return r
}

/// Doubles as the self-test for an unknown T3 version: it throws with the first field that is missing.
public func decodeShell(_ data: Data) throws -> T3Activity {
    struct Shell: Decodable { var threads: [Thread]? }
    struct Thread: Decodable { var id, updatedAt, activeRunId: String? }
    guard let threads = try JSONDecoder().decode(Shell.self, from: data).threads else { throw T3SelfTest.missing("threads") }
    return T3Activity(try threads.map { t in
        guard let id = t.id else { throw T3SelfTest.missing("id") }
        guard let at = t.updatedAt.flatMap(isoDate) else { throw T3SelfTest.missing("updatedAt") }
        return T3Thread(id: id, updatedAt: at, active: t.activeRunId != nil)
    })
}

/// What to tell the user, or nil when the read worked. `status` is nil when nothing answered.
public func t3Problem(status: Int?) -> String? {
    switch status {
    case nil: "T3 is not running"
    case 401, 403: "Reconnect T3"
    case .some(200..<300): nil
    case .some(let code): "T3 answered with error \(code)"
    }
}
