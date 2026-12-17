import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import CherryCore

// CF-382: the app reads the board only from CherryAgent's socket and answers through `POST agent/answer`.

/// Fails every request, whatever its host, and remembers the hosts it was given.
final class RefuseEveryHost: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var hosts: [String] = []
    private static let lock = NSLock()
    static func seen() -> [String] { lock.lock(); defer { lock.unlock() }; return hosts }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lock.lock(); Self.hosts.append(request.url?.host ?? ""); Self.lock.unlock()
        client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
    }
    override func stopLoading() {}
}

private final class Seen: @unchecked Sendable {
    private let lock = NSLock()
    private var all: [AgentRequest] = []
    func add(_ r: AgentRequest) { lock.lock(); all.append(r); lock.unlock() }
    var requests: [AgentRequest] { lock.lock(); defer { lock.unlock() }; return all }
}

private func tempHome() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("cf-\(UUID().uuidString.prefix(8))")
}

@Suite(.serialized) struct AgentOnlyAppTests {
    @Test("the board is read only from the agent") func boardFromTheAgentOnly() async throws {
        let home = tempHome()
        let socket = home.appendingPathComponent("Library/Application Support/Cherry Flow/agent.sock").path
        // No config at all, a Trello config, and an unreadable one: always the agent's default socket.
        #expect(CherryApp.store(config: nil, home: home) == .cherry(socket: socket))
        #expect(CherryApp.store(config: Data(#"{"boardId":"b1","keychain":{"service":"dispatcher"}}"#.utf8), home: home) == .cherry(socket: socket))
        #expect(CherryApp.store(config: Data("not json".utf8), home: home) == .cherry(socket: socket))
        #expect(CherryApp.store(config: Data(#"{"store":{"kind":"cherry","socket":"/tmp/other.sock"}}"#.utf8), home: home) == .cherry(socket: "/tmp/other.sock"))
        #expect(cardStore(config: Data(#"{"boardId":"b1"}"#.utf8)).socket == CherryApp.defaultSocket())

        // Every read the app makes is built for the agent, without a key or token.
        let reader = CherryApp.reader(config: nil)
        let reads = [reader.board(), reader.comments(card: "CF-1"), reader.card("CF-1")]
        for r in reads {
            #expect(r.url?.host == "cherry-agent")
            #expect(r.value(forHTTPHeaderField: "Authorization") == nil)
        }
        let answer = CherryWriter().answer(card: "CF-1", text: "retry", ask: nil)
        #expect(answer.url?.host == "cherry-agent" && answer.url?.path == "/agent/answer" && answer.httpMethod == "POST")
        // A free comment (an override, a stage approval) answers no question, so it takes the agent's comment route.
        let free = CherryWriter().comment(card: "CF-1", text: "override: smaller")
        #expect(free.url?.host == "cherry-agent" && free.url?.path == "/1/cards/CF-1/actions/comments")

        // The app's loader sends card requests to the agent and nothing to the network.
        RefuseEveryHost.hosts = []
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RefuseEveryHost.self]
        let seen = Seen()
        let web = AppWeb(session: URLSession(configuration: config)) { r in seen.add(r); return (200, Data("[]".utf8)) }
        for r in reads + [answer, AgentReader(boardID: "b1").board()] { _ = await web.load(r) }
        #expect(seen.requests.count == 5)
        #expect(seen.requests.allSatisfy { !$0.target.contains("key=") && !$0.target.contains("token=") })
        #expect(RefuseEveryHost.seen().isEmpty)
        // The fake does refuse what reaches it: a T3 or GitHub request still goes to the network.
        let other = await web.load(URLRequest(url: URL(string: "https://example.invalid/x")!))
        #expect(other.status == nil && RefuseEveryHost.seen() == ["example.invalid"])
        // CF-384: the agent route no longer takes Trello's host, so nothing is built for it.
        #expect(agentRoute(URLRequest(url: URL(string: "https://api.trello.com/1/boards/b1/lists")!)) == nil)
    }

    @Test("decision answers carry the card, the text and the question") func answerRequestShape() throws {
        let ask = TrelloComment(at: Date(timeIntervalSince1970: 1_796_731_200), text: "Which one?", id: "c-ask")
        let r = CherryWriter().answer(card: "CF-7", text: "the second", ask: ask)
        let route = try #require(agentRoute(r))
        #expect(route.method == "POST" && route.target == "/agent/answer")
        #expect(route.headers["X-Cherry-Author"] == "user" && route.headers["Content-Type"] == "application/json")
        let body = try #require(try JSONSerialization.jsonObject(with: route.body) as? [String: Any])
        #expect(body["card"] as? String == "CF-7" && body["text"] as? String == "the second" && body["ask"] as? String == "c-ask")
    }

    @Test("no agent shows agent not running") func noAgent() async throws {
        let home = tempHome()
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let socket = home.appendingPathComponent("agent.sock").path // nothing listens here
        let web = AppWeb(socket: socket)
        let board = await web.load(CherryApp.reader(config: nil).board())
        #expect(board.status == nil)
        #expect(CherryApp.boardState(status: board.status) == .agentNotRunning)
        #expect(CherryApp.boardState(status: 200) == .read)
        #expect(CherryApp.boardState(status: 500) == .failed(500))
        #expect(agentNotRunningText.contains("Settings ▸ Agent"))
    }
}
