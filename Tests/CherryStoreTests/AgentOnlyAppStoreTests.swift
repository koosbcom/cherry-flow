import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
import CherryCore
@testable import CherryStore

// CF-382: the app on the real agent, on a temporary socket. Answers go to `POST agent/answer` through AgentWriteGate.

private let noon = Date(timeIntervalSince1970: 1_796_731_200)
private func tid(_ minutesAgo: Double, _ tail: String) -> String { String(format: "%08x", Int(noon.timeIntervalSince1970 - minutesAgo * 60)) + tail }
private final class Clock: @unchecked Sendable { var t = noon; func tick() -> Date { t += 1; return t } }
private final class Box<T>: @unchecked Sendable {
    private let lock = NSLock(); private var v: T
    init(_ v: T) { self.v = v }
    var value: T { lock.lock(); defer { lock.unlock() }; return v }
    func update(_ f: (inout T) -> Void) { lock.lock(); f(&v); lock.unlock() }
}

/// A real CherryAgent on a socket under the temporary folder, served on its own thread until `stop`.
private final class LiveAgent: @unchecked Sendable {
    let dir: URL, socket: String, store: Store, server: AgentServer
    let paths = Box<[String]>([])
    private let running = Box(true)
    private let finished = DispatchSemaphore(value: 0)

    init(dispatcher: @escaping @Sendable (Store) -> DispatcherData?) throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("cf-\(UUID().uuidString.prefix(8))")
        socket = dir.appendingPathComponent("agent.sock").path
        let s = try Store(path: ":memory:", now: Clock().tick)
        store = s
        server = try AgentServer(socket: socket, router: Router(store: s, dispatcher: { dispatcher(s) }))
        server.onRequest = { [paths] r in paths.update { $0.append("\(r.method) \(r.path)") } }
        let (server, running, finished) = (server, running, finished)
        Thread { while running.value { server.serveOne(waitingAtMost: 50) }; finished.signal() }.start()
    }

    func stop() {
        running.update { $0 = false }
        finished.wait()
        server.close()
        try? FileManager.default.removeItem(at: dir)
    }
}

/// One card in Needs Sergio with an open question from the dispatcher; the dispatcher's state says it is asking.
private func askingAgent() throws -> (LiveAgent, TrelloComment) {
    let askAt = Box<Date?>(nil)
    let agent = try LiveAgent { _ in
        askAt.value.map { DispatcherData(cards: ["CF-1": CardState(shortLink: "Aaaa1111", repo: "acme/shop", phase: .asking, phaseAt: $0, askAt: $0)]) }
    }
    _ = try agent.store.importBoard(Data("""
    {"id":"b1","lists":[{"id":"l-todo","name":"To Do","pos":1},{"id":"l-need","name":"Needs Sergio","pos":5}],
     "cards":[{"id":"\(tid(90, "aaaaaaaaaaaaaaaa"))","shortLink":"Aaaa1111","name":"[Shop] One","desc":"Repo: acme/shop","idList":"l-need","pos":1}]}
    """.utf8), actions: Data("[]".utf8))
    try agent.store.comment("CF-1", "Dispatcher | Sergio ask: Build failed twice. Reply retry to run it again.", by: .dispatcher)
    let ask = try #require(latestAsk(try decodeComments(agent.store.comments("CF-1"))))
    askAt.update { $0 = ask.at }
    return (agent, ask)
}

private func userComments(_ s: Store) throws -> [String] {
    try decodeComments(s.comments("CF-1")).filter { !looksSigned($0.text) }.map(\.text)
}

private func sender(_ web: AppWeb, dispatcher: DispatcherData?) -> AnswerSender {
    AnswerSender(reader: CherryApp.reader(config: nil), writer: .agent, dispatcher: { dispatcher }, web: { await web.load($0) }, pause: { _ in })
}

@Suite(.serialized) struct AgentOnlyAppStoreTests {
    @Test("decision answers go to agent/answer") func answersGoToAgentAnswer() async throws {
        let (agent, ask) = try askingAgent()
        defer { agent.stop() }
        let web = AppWeb(socket: agent.socket)
        let dispatcher = DispatcherData(cards: ["CF-1": CardState(shortLink: "Aaaa1111", repo: "acme/shop", phase: .asking, phaseAt: ask.at, askAt: ask.at)])
        let answer = PendingAnswer(id: "CF-1", title: "[Shop] One", text: "retry", typed: false, ask: ask, sendAt: noon)

        guard case .sent = await sender(web, dispatcher: dispatcher).send(answer) else { Issue.record("the answer was not sent"); return }
        #expect(try userComments(agent.store) == ["retry"])
        #expect(try agent.store.changes(since: .distantPast).last.map { [$0.author, $0.kind, $0.detail] } == ["user", "comment", "retry"])
        #expect(agent.paths.value.contains("POST /agent/answer"))
        #expect(!agent.paths.value.contains { $0.hasPrefix("POST /1/") }) // not the Trello-shaped comment route

        // The same answer again is refused: by the app's own check, and by the agent when it is sent straight to the route.
        guard case .notSent = await sender(web, dispatcher: dispatcher).send(answer) else { Issue.record("a second answer was sent"); return }
        let again = AgentWriteGate(socket: agent.socket).send(try #require(agentRoute(TrelloWriter.agent.answer(card: "CF-1", text: "retry", ask: ask))))
        guard case .answered(let status, let data) = again else { Issue.record("the route was not reached: \(again)"); return }
        #expect(status == 403)
        #expect(String(decoding: data, as: UTF8.self).contains("already answered"))
        #expect(try userComments(agent.store) == ["retry"])
    }

    @Test("agent/answer checks the question and the text itself") func routeChecks() throws {
        let (agent, ask) = try askingAgent()
        defer { agent.stop() }
        let gate = AgentWriteGate(socket: agent.socket)
        func post(_ text: String, ask: TrelloComment?) throws -> Int? {
            guard case .answered(let status, _) = gate.send(try #require(agentRoute(TrelloWriter.agent.answer(card: "CF-1", text: text, ask: ask)))) else { return nil }
            return status
        }
        #expect(try post("  ", ask: ask) == 403) // answerProblem: empty
        #expect(try post("Bot | retry", ask: ask) == 403) // would look like an agent's
        #expect(try post("retry", ask: TrelloComment(at: ask.at, text: ask.text, id: "an-older-question")) == 403)
        #expect(try userComments(agent.store).isEmpty)
        // Without X-Cherry-Author: user, text is not taken as Sergio's answer.
        var route = try #require(agentRoute(TrelloWriter.agent.answer(card: "CF-1", text: "retry", ask: ask)))
        route.headers["X-Cherry-Author"] = "dispatcher"
        guard case .answered(let status, _) = gate.send(route) else { Issue.record("not sent"); return }
        #expect(status == 403)
        #expect(try userComments(agent.store).isEmpty)
        #expect(try post("retry", ask: ask) == 200)
        #expect(try userComments(agent.store) == ["retry"])
    }

    @Test("agent/answer is refused on a version mismatch") func refusedOnMismatch() async throws {
        let (agent, ask) = try askingAgent()
        defer { agent.stop() }
        let refused = Box<[AgentVersionState]>([])
        // The real agent answers /health with its own version; this app says it is another one.
        let web = AppWeb(socket: agent.socket, app: "0.0.9", refused: { state in refused.update { $0.append(state) } })
        let dispatcher = DispatcherData(cards: ["CF-1": CardState(shortLink: "Aaaa1111", repo: "acme/shop", phase: .asking, phaseAt: ask.at, askAt: ask.at)])
        let answer = PendingAnswer(id: "CF-1", title: "[Shop] One", text: "retry", typed: false, ask: ask, sendAt: noon)

        let result = await sender(web, dispatcher: dispatcher).send(answer)
        #expect(result == .notSent(agentMismatchText(app: "0.0.9", agent: appVersion)))
        #expect(refused.value == [.mismatch(app: "0.0.9", agent: appVersion)]) // the app shows D15's warning from this
        #expect(agent.paths.value.contains("GET /health"))
        #expect(!agent.paths.value.contains("POST /agent/answer"))
        #expect(try userComments(agent.store).isEmpty)
    }

    @Test("the columns count the same on the agent as they did on Trello") func columnParity() throws {
        // One invented board, as Trello's API answered `GET /1/boards/<id>/lists?cards=open` and as an export for the agent.
        let lists: [(id: String, name: String, cards: Int)] = [
            ("l-back", "Backlog", 2), ("l-todo", "To Do", 3), ("l-ready", "Ready", 1), ("l-build", "Building", 2),
            ("l-ver", "Verifying", 1), ("l-need", "Needs Sergio", 2), ("l-done", "Done", 4), ("l-disc", "Discarded", 1),
        ]
        var n = 0, apiLists: [String] = [], exportCards: [String] = []
        for l in lists {
            var apiCards: [String] = []
            for _ in 0..<l.cards {
                n += 1
                let id = tid(Double(200 - n), String(format: "%016x", n)), short = String(format: "Sh%06d", n)
                let name = "[Shop] Task \(n)", desc = "Repo: acme/shop"
                apiCards.append(#"{"id":"\#(id)","shortLink":"\#(short)","name":"\#(name)","desc":"\#(desc)","labels":[],"dateLastActivity":"2026-12-10T10:00:00.000Z"}"#)
                exportCards.append(#"{"id":"\#(id)","shortLink":"\#(short)","name":"\#(name)","desc":"\#(desc)","idList":"\#(l.id)","pos":\#(n)}"#)
            }
            apiLists.append(#"{"id":"\#(l.id)","name":"\#(l.name)","cards":[\#(apiCards.joined(separator: ","))]}"#)
        }
        let trelloReply = Data("[\(apiLists.joined(separator: ","))]".utf8)
        let export = #"{"id":"b1","lists":[\#(lists.enumerated().map { #"{"id":"\#($1.id)","name":"\#($1.name)","pos":\#($0)}"# }.joined(separator: ","))],"cards":[\#(exportCards.joined(separator: ","))]}"#

        let s = try Store(path: ":memory:", now: Clock().tick)
        _ = try s.importBoard(Data(export.utf8), actions: Data("[]".utf8))
        let router = Router(store: s, dispatcher: { nil })
        let read = try #require(agentRoute(CherryApp.reader(config: nil).board()))
        let parts = read.target.split(separator: "?", maxSplits: 1)
        let reply = router.handle(HTTPRequest(method: read.method, path: String(parts[0]), query: parts.count > 1 ? formDecode(String(parts[1])) : [:],
                                              headers: Dictionary(uniqueKeysWithValues: read.headers.map { ($0.key.lowercased(), $0.value) }), body: read.body))
        #expect(reply.status == 200)

        func counts(_ data: Data) throws -> [ListKind: Int] {
            let snapshot = buildSnapshot(trello: try decodeLists(data), dispatcher: DispatcherData(), t3: nil, now: noon)
            var out: [ListKind: Int] = [:]
            for kind in ListKind.allCases { out[kind] = snapshot.tasks.filter { $0.list == kind }.count }
            for column in snapshot.columns() { #expect(column.tasks.count == out[column.kind]) }
            return out
        }
        let expected: [ListKind: Int] = [.backlog: 2, .toDo: 3, .ready: 1, .building: 2, .verifying: 1, .needsYou: 2, .done: 4, .discarded: 1]
        #expect(try counts(trelloReply) == expected) // the old path
        #expect(try counts(reply.body) == expected) // the agent
    }
}
