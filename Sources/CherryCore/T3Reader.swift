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

public func t3ThreadRequest(base: URL, token: String, thread: String) -> URLRequest {
    var plain = CharacterSet.alphanumerics
    plain.insert(charactersIn: "-_.~")
    var r = t3ShellRequest(base: base, token: token)
    r.url = URL(string: "\(base.absoluteString)/api/orchestration/threads/\(thread.addingPercentEncoding(withAllowedCharacters: plain) ?? "")")
    return r
}

/// One thread: who said what, and how its runs ended. Finds messages the way `t3ctl` does.
struct T3Snapshot {
    var messages: [(user: Bool, text: String)]
    var runs: [String]
    var latestRunHitQuota: Bool
    /// Kinds of the thread's requests still waiting for a person ("approval", "user_input", …), oldest first.
    var pending: [String] = []

    init?(_ data: Data) {
        struct File: Decodable { struct P: Decodable { var turnItems: [Item]; var runs: [Run]?; var runtimeRequests: [Request]? }; var projection: P }
        struct Request: Decodable { var kind: String?; var status: String? }
        struct Run: Decodable {
            var status: String?
            var quotaError: Bool

            enum CodingKeys: CodingKey { case status, error, errorMessage }
            struct Failure: Decodable { var message: String? }

            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                status = try c.decodeIfPresent(String.self, forKey: .status)
                let message = (try? c.decode(String.self, forKey: .errorMessage))
                    ?? (try? c.decode(String.self, forKey: .error))
                    ?? (try? c.decode(Failure.self, forKey: .error))?.message
                quotaError = message.map(isQuotaProblem) ?? false
            }
        }
        struct Item: Decodable {
            var role, kind, type, text: String?
            enum CodingKeys: CodingKey { case role, kind, type, text }
            init(from decoder: Decoder) throws { // other items may use these names for something else
                let c = try decoder.container(keyedBy: CodingKeys.self)
                role = try? c.decode(String.self, forKey: .role); kind = try? c.decode(String.self, forKey: .kind); type = try? c.decode(String.self, forKey: .type); text = try? c.decode(String.self, forKey: .text)
            }
        }
        guard let p = try? JSONDecoder().decode(File.self, from: data).projection else { return nil }
        runs = (p.runs ?? []).map { $0.status ?? "" }
        latestRunHitQuota = p.runs?.last?.quotaError == true
        pending = (p.runtimeRequests ?? []).filter { $0.status == "pending" }.map { $0.kind ?? "request" }
        messages = p.turnItems.compactMap { i in
            guard let who = (i.role ?? i.kind ?? i.type)?.lowercased(), let text = i.text, !text.allSatisfy(\.isWhitespace), who.contains(/user|assistant|message/) else { return nil }
            return (who.contains("user"), text)
        }
    }
}
