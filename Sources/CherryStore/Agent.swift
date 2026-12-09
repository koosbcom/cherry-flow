import Foundation
import CherryCore
#if canImport(Glibc)
import Glibc
let streamType = Int32(SOCK_STREAM.rawValue)
func sysClose(_ fd: Int32) -> Int32 { Glibc.close(fd) }
#elseif canImport(Darwin)
import Darwin
let streamType = SOCK_STREAM
func sysClose(_ fd: Int32) -> Int32 { Darwin.close(fd) }
#endif

public struct HTTPRequest: Sendable {
    public var method: String, path: String, query: [String: String], headers: [String: String], body: Data
    public init(method: String, path: String, query: [String: String] = [:], headers: [String: String] = [:], body: Data = Data()) {
        self.method = method; self.path = path; self.query = query; self.headers = headers; self.body = body
    }
}

public struct HTTPResponse: Equatable, Sendable {
    public var status: Int, body: Data
}

public final class Router: @unchecked Sendable {
    public init(store: Store, dispatcher: @escaping () -> DispatcherData?) {}
    public func handle(_ r: HTTPRequest) -> HTTPResponse { HTTPResponse(status: 500, body: Data()) }
}

public final class AgentServer: @unchecked Sendable {
    public init(socket: String, router: Router) throws {}
    public func serveOne() {}
    public func close() {}
}

extension Store {
    public func backup(into folder: URL, now: Date, keep: Int = 14) throws -> URL? { nil }
}
