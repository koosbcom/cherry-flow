import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import CherryCore
@testable import CherryStore

// CF-312: CherryAgent's side of "Mark as delivered". The app's own requests move the card to Done and post the comment as
// the user; an agent that tries to change a card's status is refused, as before. Every sample is invented.

private let noon = Date(timeIntervalSince1970: 1_796_731_200)
private func tid(_ minutesAgo: Double, _ tail: String) -> String { String(format: "%08x", Int(noon.timeIntervalSince1970 - minutesAgo * 60)) + tail }
private let askText = "Builder asks: the work is already on main. Close it as a no-op?"

private func board() throws -> Store {
    let s = try Store(path: ":memory:", now: { noon })
    _ = try s.importBoard(Data("""
    {"id":"b1","lists":[{"id":"l-todo","name":"To Do","pos":1},{"id":"l-build","name":"Building","pos":3},{"id":"l-need","name":"Needs Sergio","pos":5},{"id":"l-done","name":"Done","pos":6}],
     "cards":[{"id":"\(tid(90, "aaaaaaaaaaaaaaaa"))","shortLink":"Aaaa1111","name":"[Garden] Water schedule","desc":"Repo: acme/garden","idList":"l-need","pos":1}]}
    """.utf8), actions: Data("[]".utf8))
    try s.comment("CF-1", "Dispatcher | Sergio ask: \(askText)\nReply with a comment on this card; I pass it on and resume.", by: .dispatcher, at: noon.addingTimeInterval(-600))
    return s
}

/// The app's request, as CherryAgent's socket gets it: the app writes as the user.
private func route(_ router: Router, _ request: URLRequest, author: String? = "user") throws -> HTTPResponse {
    let x = try #require(agentRoute(request))
    let parts = x.target.split(separator: "?", maxSplits: 1)
    let query = parts.count > 1 ? formDecode(String(parts[1])) : [:]
    var headers = Dictionary(uniqueKeysWithValues: x.headers.map { ($0.key.lowercased(), $0.value) })
    headers["x-cherry-author"] = author
    return router.handle(HTTPRequest(method: x.method, path: String(parts[0]), query: query, headers: headers, body: x.body))
}

private func list(_ s: Store) throws -> String? {
    let all = try JSONSerialization.jsonObject(with: s.lists()) as? [[String: Any]] ?? []
    return all.first { (($0["cards"] as? [[String: Any]]) ?? []).contains { $0["id"] as? String == "CF-1" } }?["id"] as? String
}

private func ask(_ s: Store) throws -> TrelloComment { try #require(latestAsk(try decodeComments(s.comments("CF-1", limit: 10)))) }

@Suite struct MarkDeliveredStoreTests {
    @Test("S1 S2 the app's requests move the card to Done and post one comment as the user, with the reason") func delivered() async throws {
        let s = try board(), router = Router(store: s, dispatcher: { nil })
        var d = Decision(kind: .question)
        d.card = TaskItem(id: "CF-1", shortLink: "CF-1", url: URL(string: "cherryflow://card/CF-1")!, project: "Garden", title: "Water schedule", list: .needsYou, status: "", running: false)
        d.ask = try ask(s)
        let since = d.ask?.id
        let steps = DeliveredSteps(
            moveToDone: { let r = try! route(router, CherryWriter().move(card: "CF-1", toList: "l-done", ifIn: "l-need", since: since)); return (r.status, "") },
            comment: { text in try! route(router, CherryWriter().comment(card: "CF-1", text: text)).status == 200 ? nil : SendBackProblem(message: "no") })
        let out = try await performMarkDelivered(d, reason: "Already on main.", now: noon, timeZone: TimeZone(identifier: "UTC")!, steps: steps).get()
        #expect(try list(s) == "l-done" && out.commented)
        let comments = try JSONSerialization.jsonObject(with: s.comments("CF-1", limit: 10)) as? [[String: Any]] ?? []
        let mine = comments.filter { (($0["data"] as? [String: Any])?["text"] as? String)?.hasPrefix(deliveredSignature) == true }
        #expect(mine.count == 1)
        let text = (mine.first?["data"] as? [String: Any])?["text"] as? String ?? ""
        #expect(text.contains("on 2026-12-08 at 12:00 (+00:00)") && text.hasSuffix("Reason:\n> Already on main."))
        // Written as the user, in the card's history.
        let log = try s.changes(since: noon.addingTimeInterval(-60))
        #expect(log.contains { $0.kind == "move" && $0.author == "user" && $0.detail == "to Done" })
        #expect(log.contains { $0.kind == "comment" && $0.author == "user" && $0.detail.hasPrefix(deliveredSignature) })
    }

    @Test("S3 a card the dispatcher commented on after the ask shown is not moved") func dispatcherMovedOn() throws {
        let s = try board(), router = Router(store: s, dispatcher: { nil })
        let shown = try ask(s)
        try s.comment("CF-1", "Dispatcher | Got Sergio's answer; resuming building.", by: .dispatcher, at: noon)
        let r = try route(router, CherryWriter().move(card: "CF-1", toList: "l-done", ifIn: "l-need", since: shown.id))
        let stayed = try list(s)
        #expect(r.status == 409 && stayed == "l-need")
        // Already moved out of Needs you by the dispatcher: refused as well.
        try s.move("CF-1", toList: "l-build", by: .dispatcher)
        #expect(try route(router, CherryWriter().move(card: "CF-1", toList: "l-done", ifIn: "l-need")).status == 409)
        #expect(try list(s) == "l-build")
    }

    @Test("S4 AC4 an agent that tries to change the card's status is refused, as before") func agentRefused() throws {
        let s = try board(), router = Router(store: s, dispatcher: { nil })
        // Over CherryAgent's card route, an agent's name is not an author that may write.
        for author in ["agent:builder", "builder", nil] {
            let r = try route(router, CherryWriter().move(card: "CF-1", toList: "l-done"), author: author)
            #expect(r.status == 400, "\(author ?? "no author")")
        }
        #expect(try list(s) == "l-need")
        // Over MCP, the agents' only door: no tool changes a card's list, and one that would is refused.
        let call: AgentCall = { method, target, body in
            let parts = target.split(separator: "?", maxSplits: 1)
            let r = router.handle(HTTPRequest(method: method, path: String(parts[0]), query: parts.count > 1 ? formDecode(String(parts[1])) : [:], headers: body == nil ? [:] : ["content-type": "application/json"], body: body ?? Data()))
            return (r.status, r.body)
        }
        let server = MCPServer(call: call)
        let listed = try #require(server.handle(Data(#"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#.utf8)))
        let tools = ((try JSONSerialization.jsonObject(with: listed) as? [String: Any])?["result"] as? [String: Any])?["tools"] as? [[String: Any]] ?? []
        let names = tools.compactMap { $0["name"] as? String }
        #expect(!names.isEmpty && !names.contains { $0.contains("move") || $0.contains("status") || $0.contains("deliver") })
        for name in ["cherry_flow_move", "cherry_flow_mark_delivered"] {
            let out = try #require(server.handle(Data(#"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"\#(name)","arguments":{"card":"CF-1","list":"Done","agent":"builder"}}}"#.utf8)))
            let reply = try JSONSerialization.jsonObject(with: out) as? [String: Any]
            #expect((reply?["result"] as? [String: Any])?["isError"] as? Bool == true || reply?["error"] != nil, "\(name)")
        }
        // Creating a task straight into Done is refused too.
        let created = try #require(server.handle(Data(#"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"cherry_flow_create_task","arguments":{"list":"Done","title":"[Garden] Close it","description":"x","agent":"builder"}}}"#.utf8)))
        #expect(((try JSONSerialization.jsonObject(with: created) as? [String: Any])?["result"] as? [String: Any])?["isError"] as? Bool == true)
        // From the shell, there is no such command.
        #expect(runCommand(["move", "CF-1", "--list", "Done", "--agent", "builder"], call: call, readFile: { _ in nil }).code == 2)
        #expect(try list(s) == "l-need")
    }
}
