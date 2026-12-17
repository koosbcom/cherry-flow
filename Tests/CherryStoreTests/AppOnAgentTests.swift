import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
import CherryCore
@testable import CherryStore

// Spec: specs/step-3e-app.md. The app's own requests, answered by the real router.

private let noon = Date(timeIntervalSince1970: 1_796_731_200)
private func tid(_ minutesAgo: Double, _ tail: String) -> String { String(format: "%08x", Int(noon.timeIntervalSince1970 - minutesAgo * 60)) + tail }
private final class Clock: @unchecked Sendable { var t = noon; func tick() -> Date { t += 1; return t } }

@Suite struct AppOnAgentTests {
    @Test("E7 the app's reads and writes work on CherryAgent as they did on Trello") func appRequests() throws {
        let s = try Store(path: ":memory:", now: Clock().tick)
        let a = tid(90, "aaaaaaaaaaaaaaaa")
        _ = try s.importBoard(Data("""
        {"id":"b1","lists":[{"id":"l-back","name":"Backlog","pos":0},{"id":"l-todo","name":"To Do","pos":1},{"id":"l-ready","name":"Ready","pos":2},{"id":"l-need","name":"Needs Sergio","pos":5},{"id":"l-disc","name":"Discarded","pos":8}],
         "labels":[{"id":"lab1","name":"PI-33","color":"green"}],
         "cards":[{"id":"\(a)","shortLink":"Aaaa1111","name":"[Shop] One","desc":"Repo: acme/shop","idList":"l-need","pos":1,"idLabels":["lab1"]}]}
        """.utf8), actions: Data("[]".utf8))
        for n in 0..<80 { try s.comment("CF-1", "Dispatcher | step \(n)", by: .dispatcher) }
        let router = Router(store: s, dispatcher: { nil })
        func send(_ r: URLRequest) throws -> (Int, Data) {
            let x = try #require(agentRoute(r))
            let parts = x.target.split(separator: "?", maxSplits: 1)
            let res = router.handle(HTTPRequest(method: x.method, path: String(parts[0]), query: parts.count > 1 ? formDecode(String(parts[1])) : [:],
                                                headers: Dictionary(uniqueKeysWithValues: x.headers.map { ($0.key.lowercased(), $0.value) }), body: x.body))
            return (res.status, res.body)
        }
        let reader = TrelloReader(boardID: "b1", key: "k", token: "t"), writer = TrelloWriter(key: "k", token: "t")
        let (status, board) = try send(reader.board())
        #expect(status == 200)
        let lists = try decodeLists(board)
        let card = try #require(lists.first { $0.name == "Needs Sergio" }?.cards.first)
        #expect(card.id == "CF-1" && card.shortLink == "Aaaa1111" && card.labels == ["PI-33"] && card.desc == "Repo: acme/shop")
        #expect(listIDs(board)[.ready] == "l-ready")
        #expect(try decodeComments(send(reader.comments(card: "CF-1")).1).count == 80) // the app asks for up to 200
        #expect(try send(reader.card("CF-1")).0 == 200)
        #expect(try send(writer.comment(card: "CF-1", text: "retry")).0 == 200)
        let last = try s.changes(since: .distantPast).last
        #expect(last?.author == "user" && last?.detail == "retry")
        let w = CherryWriter()
        #expect(try send(w.move(card: "CF-1", toList: "l-ready")).0 == 200)
        #expect(try decodeLists(send(reader.board()).1).first { $0.name == "Ready" }?.cards.first?.id == "CF-1")
        let (made, body) = try send(w.create(list: "l-todo", name: "[Shop] Typed by hand", desc: "Repo: acme/shop"))
        #expect(made == 200 && String(decoding: body, as: UTF8.self).contains("CF-2"))
        #expect(try send(w.comment(card: "CF-2", text: "override: smaller")).0 == 200)
        #expect(try s.changes(since: .distantPast).filter { $0.author == "user" }.map(\.kind) == ["comment", "move", "create", "comment"])
    }

    @Test("E8 the app's files move from Trello ids to CF ids") func rewriteFiles() throws {
        let s = try Store(path: ":memory:", now: Clock().tick)
        let a = tid(90, "aaaaaaaaaaaaaaaa"), b = tid(60, "bbbbbbbbbbbbbbbb")
        _ = try s.importBoard(Data("""
        {"id":"b1","lists":[{"id":"l1","name":"To Do","pos":1}],
         "cards":[{"id":"\(a)","shortLink":"Aaaa1111","name":"one","idList":"l1","pos":1},{"id":"\(b)","shortLink":"Bbbb2222","name":"two","idList":"l1","pos":2}]}
        """.utf8), actions: Data("[]".utf8))
        let file = #"{"features":{"\#(a)":"PI-33"},"deliverables":[{"rollout":"\#(b)","cards":{"\#(a)":{"stage":"done"},"\#(b)":{"stage":"moving"}},"note":"see Aaaa1111","name":"\#(a) in text stays"}],"board":"b1"}"#
        let (out, changed) = try rewriteIDs(Data(file.utf8), store: s)
        let text = String(decoding: out, as: UTF8.self)
        #expect(changed == 4)
        #expect(text.contains(#""CF-1":"PI-33""#) && text.contains(#""rollout":"CF-2""#) && text.contains(#""CF-1":{"stage":"done"}"#))
        #expect(text.contains("see Aaaa1111") && text.contains("\(a) in text stays") && text.contains(#""board":"b1""#)) // only whole ids
        let again = try rewriteIDs(out, store: s)
        #expect(again.changed == 0)
        let back = try rewriteIDs(out, store: s, toTrello: true) // for an undo
        #expect(back.changed == 4 && String(decoding: back.data, as: UTF8.self).contains(#""rollout":"\#(b)""#))
    }

    // CF-376: the app writes through AgentWriteGate, which reads /health first and refuses a write to an agent of another version.
    private func agentWithOneCard() throws -> (Store, AgentWriteGate.Transport) {
        let s = try Store(path: ":memory:", now: Clock().tick)
        _ = try s.importBoard(Data("""
        {"id":"b1","lists":[{"id":"l-todo","name":"To Do","pos":1},{"id":"l-ready","name":"Ready","pos":2}],
         "cards":[{"id":"\(tid(90, "aaaaaaaaaaaaaaaa"))","shortLink":"Aaaa1111","name":"[Shop] One","desc":"Repo: acme/shop","idList":"l-todo","pos":1}]}
        """.utf8), actions: Data("[]".utf8))
        let router = Router(store: s, dispatcher: { nil })
        let transport: AgentWriteGate.Transport = { x in
            let parts = x.target.split(separator: "?", maxSplits: 1)
            let res = router.handle(HTTPRequest(method: x.method, path: String(parts[0]), query: parts.count > 1 ? formDecode(String(parts[1])) : [:],
                                                headers: Dictionary(uniqueKeysWithValues: x.headers.map { ($0.key.lowercased(), $0.value) }), body: x.body))
            return (res.status, res.body)
        }
        return (s, transport)
    }

    @Test("T44 a mismatched agent is not written through") func mismatchedAgentRefused() throws {
        let (s, transport) = try agentWithOneCard()
        let gate = AgentWriteGate(app: "0.0.9", transport: transport)
        #expect(gate.versionState() == .mismatch(app: "0.0.9", agent: appVersion))
        let text = "Cherry Flow's background agent is version \(appVersion); this app is 0.0.9. Run the installer from Settings ▸ Agent."
        let before = try s.changes(since: .distantPast).count
        let w = CherryWriter()
        for write in [w.comment(card: "CF-1", text: "retry"), w.move(card: "CF-1", toList: "l-ready"), w.create(list: "l-todo", name: "[Shop] Two", desc: "x"),
                      TrelloWriter(key: "k", token: "t").comment(card: "CF-1", text: "answer")] {
            let route = try #require(agentRoute(write))
            #expect(gate.send(route) == .refused(.mismatch(app: "0.0.9", agent: appVersion), text))
        }
        #expect(try s.changes(since: .distantPast).count == before)
        #expect(try s.resolve("CF-2") == nil)
    }

    @Test("T44 a write stamped with another app version is refused by the agent itself") func agentRefusesOtherAppVersion() throws {
        let (s, transport) = try agentWithOneCard()
        let before = try s.changes(since: .distantPast).count
        var route = try #require(agentRoute(CherryWriter().comment(card: "CF-1", text: "retry")))
        route.headers[agentAppVersionHeader] = "0.0.9"
        let reply = try #require(transport(route))
        #expect(reply.status == agentWriteRefusedStatus && agentHealthVersion(reply.data) == appVersion)
        #expect(try s.changes(since: .distantPast).count == before)
        // An agent swapped in after /health said the same version: the gate still refuses, with the receiving agent's version.
        let swapped = AgentWriteGate(app: "0.0.9") { r in r.target == "/health" ? (200, Data(#"{"ok":true,"version":"0.0.9"}"#.utf8)) : transport(r) }
        #expect(swapped.send(try #require(agentRoute(CherryWriter().comment(card: "CF-1", text: "retry")))) == .refused(.mismatch(app: "0.0.9", agent: appVersion), agentMismatchText(app: "0.0.9", agent: appVersion)))
        #expect(try s.changes(since: .distantPast).count == before)
    }

    @Test("T44 same versions: the write goes through") func matchingAgentWritten() throws {
        let (s, transport) = try agentWithOneCard()
        let gate = AgentWriteGate(app: appVersion, transport: transport)
        #expect(gate.versionState() == .match)
        let route = try #require(agentRoute(CherryWriter().comment(card: "CF-1", text: "retry")))
        guard case .answered(let status, _) = gate.send(route) else { Issue.record("the write was not sent"); return }
        #expect(status == 200)
        #expect(try s.changes(since: .distantPast).last?.detail == "retry")
    }
}
