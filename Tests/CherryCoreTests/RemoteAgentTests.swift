import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif
@testable import CherryCore

/// Answers every request to a host from a handler registered for that host, so parallel tests never share one.
final class StubProtocol: URLProtocol, @unchecked Sendable {
    enum Reply { case status(Int, Data), fail }
    struct Seen { var method: String, url: URL, headers: [String: String], body: Data }

    nonisolated(unsafe) private static var replies: [String: Reply] = [:]
    nonisolated(unsafe) private static var seen: [String: [Seen]] = [:]
    private static let lock = NSLock()

    /// A session that reaches nothing but this stub, and a fresh host for it to answer on.
    static func session(_ reply: Reply) -> (URLSession, host: String) {
        let host = "agent-\(UUID().uuidString.lowercased()).example"
        lock.withLock { replies[host] = reply }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubProtocol.self]
        return (URLSession(configuration: config), host)
    }
    static func requests(_ host: String) -> [Seen] { lock.withLock { seen[host] ?? [] } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let url = request.url!, host = url.host ?? ""
        var body = request.httpBody ?? Data()
        if body.isEmpty, let stream = request.httpBodyStream {
            stream.open(); defer { stream.close() }
            var buf = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable { let n = stream.read(&buf, maxLength: buf.count); if n <= 0 { break }; body.append(contentsOf: buf[0..<n]) }
        }
        let reply = Self.lock.withLock { () -> Reply? in
            Self.seen[host, default: []].append(Seen(method: request.httpMethod ?? "GET", url: url, headers: request.allHTTPHeaderFields ?? [:], body: body))
            return Self.replies[host]
        }
        switch reply {
        case .status(let code, let data)?:
            let response = HTTPURLResponse(url: url, statusCode: code, httpVersion: "HTTP/1.1", headerFields: [:])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        case .fail?, nil:
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
        }
    }
}

@Suite struct RemoteAgentTests {
    @Test("A move built for the Mac reaches the agent over https with the token and the marker")
    func moveRequestShape() async throws {
        let (session, host) = StubProtocol.session(.status(200, Data("{}".utf8)))
        let agent = try #require(RemoteAgent(base: URL(string: "https://\(host)")!, token: "invented-token", session: session))
        let route = try #require(agentRoute(CherryWriter().move(card: "card1", toList: "list2")))
        let (status, _) = await agent.send(route)
        #expect(status == 200)
        let seen = try #require(StubProtocol.requests(host).first)
        #expect(seen.method == "PUT")
        #expect(seen.url.scheme == "https")
        #expect(seen.url.path == "/1/cards/card1")
        #expect(seen.url.query == URLComponents(string: "http://x\(route.target)")?.percentEncodedQuery)
        #expect(seen.body == route.body)
        #expect(seen.headers["Authorization"] == "Bearer invented-token")
        #expect(seen.headers["X-Cherry-Client"] == cherryFlowStoreMarker)
    }

    @Test("A comment keeps its form body")
    func commentBody() async throws {
        let (session, host) = StubProtocol.session(.status(200, Data()))
        let agent = try #require(RemoteAgent(base: URL(string: "https://\(host)")!, token: "t", session: session))
        let route = try #require(agentRoute(CherryWriter().comment(card: "card1", text: "Looks good")))
        #expect(!route.body.isEmpty)
        _ = await agent.send(route)
        let seen = try #require(StubProtocol.requests(host).first)
        #expect(seen.method == "POST")
        #expect(seen.url.path == "/1/cards/card1/actions/comments")
        #expect(seen.body == route.body)
        #expect(seen.headers["Content-Type"] == route.headers["Content-Type"])
    }

    @Test("Nothing answering gives no status")
    func noAnswer() async throws {
        let (session, host) = StubProtocol.session(.fail)
        let agent = try #require(RemoteAgent(base: URL(string: "https://\(host)")!, token: "t", session: session))
        let (status, data) = await agent.send(AgentRequest(method: "GET", target: "/health", headers: [:], body: Data()))
        #expect(status == nil)
        #expect(data.isEmpty)
    }

    @Test("A real 302 is not followed: check() reports it and the new address gets no request")
    func noRedirect() async throws {
        let destination = try LoopbackServer(reply: "HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
        let redirecting = try LoopbackServer(reply: "HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1:\(destination.port)/health\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
        defer { destination.stop(); redirecting.stop() }
        let config = URLSessionConfiguration.ephemeral
        let agent = try #require(RemoteAgent(loopbackForTesting: URL(string: "http://127.0.0.1:\(redirecting.port)")!, token: "t", session: URLSession(configuration: config)))
        #expect(await agent.check() == .unexpected(302))
        #expect(redirecting.requests == 1)
        #expect(destination.requests == 0)
    }

    @Test("A path in the base comes before the route; the route's query is kept")
    func basePath() throws {
        let agent = try #require(RemoteAgent(base: URL(string: "https://mac.example.ts.net/agent/")!, token: "t"))
        #expect(agent.url(for: "/1/cards/c1?idList=l2&pos=top")?.absoluteString == "https://mac.example.ts.net/agent/1/cards/c1?idList=l2&pos=top")
        #expect(agent.url(for: "/health")?.absoluteString == "https://mac.example.ts.net/agent/health")
    }

    @Test("init(base:) takes https only")
    func httpsOnly() {
        #expect(RemoteAgent(base: URL(string: "https://mac.example.ts.net?x=1")!, token: "t") == nil)
        #expect(RemoteAgent(base: URL(string: "https://mac.example.ts.net#top")!, token: "t") == nil)
        #expect(RemoteAgent(base: URL(string: "https://user@mac.example.ts.net")!, token: "t") == nil)
        #expect(RemoteAgent(base: URL(string: "https://mac.example.ts.net")!, token: "t") != nil)
        #expect(RemoteAgent(base: URL(string: "http://mac.example.ts.net")!, token: "t") == nil)
        #expect(RemoteAgent(base: URL(string: "http://127.0.0.1:1234")!, token: "t") == nil)
        #expect(RemoteAgent(base: URL(string: "ftp://mac.example.ts.net")!, token: "t") == nil)
    }

    @Test("init(loopbackForTesting:) takes http://127.0.0.1:<port> and nothing else")
    func loopbackOnly() {
        #expect(RemoteAgent(loopbackForTesting: URL(string: "http://127.0.0.1:1234")!, token: "t") != nil)
        #expect(RemoteAgent(loopbackForTesting: URL(string: "http://example.com")!, token: "t") == nil)
        #expect(RemoteAgent(loopbackForTesting: URL(string: "http://example.com:1234")!, token: "t") == nil)
        #expect(RemoteAgent(loopbackForTesting: URL(string: "https://127.0.0.1:1234")!, token: "t") == nil)
        #expect(RemoteAgent(loopbackForTesting: URL(string: "https://mac.example.ts.net")!, token: "t") == nil)
        #expect(RemoteAgent(loopbackForTesting: URL(string: "http://127.0.0.1")!, token: "t") == nil)
        #expect(RemoteAgent(loopbackForTesting: URL(string: "http://localhost:1234")!, token: "t") == nil)
        #expect(RemoteAgent(loopbackForTesting: URL(string: "http://user@127.0.0.1:1234")!, token: "t") == nil)
        #expect(RemoteAgent(loopbackForTesting: URL(string: "http://127.0.0.1:0")!, token: "t") == nil)
        #expect(RemoteAgent(loopbackForTesting: URL(string: "http://127.0.0.1:65536")!, token: "t") == nil)
        #expect(RemoteAgent(loopbackForTesting: URL(string: "http://127.0.0.1:1234/%2F")!, token: "t") == nil)
        #expect(RemoteAgent(loopbackForTesting: URL(string: "http://127.0.0.1:1234/")!, token: "t") != nil)
    }

    @Test("check() maps the health answer", arguments: [(200, RemoteAgent.Health.ok), (401, .unauthorized), (500, .unexpected(500))])
    func checkStatus(code: Int, expected: RemoteAgent.Health) async throws {
        let (session, host) = StubProtocol.session(.status(code, Data()))
        let agent = try #require(RemoteAgent(base: URL(string: "https://\(host)")!, token: "t", session: session))
        #expect(await agent.check() == expected)
        let seen = try #require(StubProtocol.requests(host).first)
        #expect(seen.method == "GET")
        #expect(seen.url.path == "/health")
        #expect(seen.headers["Authorization"] == "Bearer t")
    }

    @Test("check() is unreachable when the connection fails")
    func checkUnreachable() async throws {
        let (session, host) = StubProtocol.session(.fail)
        let agent = try #require(RemoteAgent(base: URL(string: "https://\(host)")!, token: "t", session: session))
        #expect(await agent.check() == .unreachable)
    }
}

/// A plain TCP listener on 127.0.0.1 that answers every connection with the same bytes and counts what it was sent.
final class LoopbackServer: @unchecked Sendable {
    let port: Int
    private let fd: Int32
    private let lock = NSLock()
    private var count = 0
    var requests: Int { lock.withLock { count } }

    struct Failed: Error {}

    init(reply: String) throws {
        #if canImport(Glibc)
        let sock = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #else
        let sock = socket(AF_INET, SOCK_STREAM, 0)
        #endif
        guard sock >= 0 else { throw Failed() }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        guard bound == 0, listen(sock, 8) == 0 else { close(sock); throw Failed() }
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(sock, $0, &len) } }
        fd = sock
        port = Int(UInt16(bigEndian: addr.sin_port))
        let bytes = Array(reply.utf8), listener = fd
        Thread.detachNewThread { [self] in
            while true {
                let c = accept(listener, nil, nil)
                if c < 0 { return }
                var seen = [UInt8](), buf = [UInt8](repeating: 0, count: 4096)
                while !String(decoding: seen, as: UTF8.self).contains("\r\n\r\n") {
                    let n = recv(c, &buf, buf.count, 0); if n <= 0 { break }; seen += buf[0..<n]
                }
                lock.withLock { count += 1 }
                _ = bytes.withUnsafeBytes { send(c, $0.baseAddress, $0.count, 0) }
                close(c)
            }
        }
    }

    func stop() { shutdown(fd, Int32(SHUT_RDWR)); close(fd) }
}
