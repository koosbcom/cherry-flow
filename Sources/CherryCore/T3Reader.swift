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

public func t3BaseURL(runtimeJSON: Data) throws -> URL { throw NotImplemented() }
public func t3ShellRequest(base: URL, token: String) -> URLRequest { URLRequest(url: URL(string: "about:blank")!) }
public func decodeShell(_ data: Data) throws -> T3Activity { throw NotImplemented() }
/// What to tell the user, or nil when the read worked. `status` is nil when nothing answered.
public func t3Problem(status: Int?) -> String? { "" }
