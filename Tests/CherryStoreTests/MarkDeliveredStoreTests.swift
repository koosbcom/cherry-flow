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

private extension URLRequest {
    /// A PUT that carries a comment and no move.
    func withComment() -> URLRequest {
        var r = self
        r.httpMethod = "PUT"
        r.setValue("application/x-www-form-urlencoded; charset=utf-8", forHTTPHeaderField: "Content-Type")
        r.httpBody = Data("comment=Marked%20delivered%20%7C%20x".utf8)
        return r
    }
}

private func ask(_ s: Store) throws -> TrelloComment { try #require(latestAsk(try decodeComments(s.comments("CF-1", limit: 10)))) }

@Suite struct MarkDeliveredStoreTests {
    /// The app's steps against this router, as AppModel+Delivered16 makes them.
    private func steps(_ router: Router) -> DeliveredSteps {
        DeliveredSteps(
            readComments: { let r = try! route(router, CherryWriter().comments(card: "CF-1")); return r.status == 200 ? try? decodeComments(r.body) : nil },
            deliver: { since, text in let r = try! route(router, CherryWriter().move(card: "CF-1", toList: "l-done", ifIn: "l-need", since: since, comment: text)); return (r.status, "") })
    }

    private func decision(_ s: Store) throws -> Decision {
        var d = Decision(kind: .question)
        d.card = TaskItem(id: "CF-1", shortLink: "CF-1", url: URL(string: "cherryflow://card/CF-1")!, project: "Garden", title: "Water schedule", list: .needsYou, status: "", running: false)
        d.ask = try ask(s)
        return d
    }

    private func delivery(_ s: Store) throws -> [String] {
        let comments = try JSONSerialization.jsonObject(with: s.comments("CF-1", limit: 50)) as? [[String: Any]] ?? []
        return comments.compactMap { ($0["data"] as? [String: Any])?["text"] as? String }.filter { $0.hasPrefix(deliveredSignature) }
    }

    @Test("S1 S2 the app's write moves the card to Done and posts one comment as the user, with the reason") func delivered() async throws {
        let s = try board(), router = Router(store: s, dispatcher: { nil })
        // A status comment the dispatcher made after the ask does not stop it (F2).
        try s.comment("CF-1", "Dispatcher | Dispatcher error 3x while waiting: timeout. Still retrying.", by: .dispatcher, at: noon.addingTimeInterval(-300))
        _ = try await performMarkDelivered(try decision(s), reason: "Already on main.", now: noon, timeZone: TimeZone(identifier: "UTC")!, steps: steps(router)).get()
        #expect(try list(s) == "l-done")
        let mine = try delivery(s)
        #expect(mine.count == 1)
        #expect(mine.first?.contains("on 2026-12-08 at 12:00 (+00:00)") == true && mine.first?.hasSuffix("Reason:\n> Already on main.") == true)
        let log = try s.changes(since: noon.addingTimeInterval(-60))
        #expect(log.contains { $0.kind == "move" && $0.author == "user" && $0.detail == "to Done" })
        #expect(log.contains { $0.kind == "comment" && $0.author == "user" && $0.detail.hasPrefix(deliveredSignature) })
    }

    @Test("F3 the move and the comment are one write: refused means neither, and a second try never posts twice") func atomic() async throws {
        let s = try board(), router = Router(store: s, dispatcher: { nil })
        let shown = try ask(s)
        try s.comment("CF-1", "Dispatcher | Sergio ask: Verifier asks: which branch?\nReply with a comment on this card; I pass it on and resume.", by: .dispatcher, at: noon)
        let refused = try route(router, CherryWriter().move(card: "CF-1", toList: "l-done", ifIn: "l-need", since: shown.id, comment: "Marked delivered | x"))
        let where0 = try list(s), none = try delivery(s)
        #expect(refused.status == 409 && where0 == "l-need" && none.isEmpty)
        // Delivered once; the same click again, as after a lost answer, is refused and adds nothing.
        let d = try decision(s)
        _ = try await performMarkDelivered(d, reason: "", now: noon, steps: steps(router)).get()
        let again = await performMarkDelivered(d, reason: "", now: noon, steps: steps(router))
        if case .success = again { Issue.record("a second delivery must be refused") }
        let once = try delivery(s), where1 = try list(s)
        #expect(once.count == 1 && where1 == "l-done")
        // A comment rides only on a move.
        #expect(try route(router, URLRequest(url: URL(string: "http://cherry-agent/1/cards/CF-1?name=x")!).withComment()).status == 400)
    }

    /// The two rules of the dispatcher's tick that decide whether a card waiting for Sergio resumes, as written in
    /// ~/OpenBot/scripts/dispatcher/lib/engine.mjs (tick) and core.mjs (humanComments, SIGNED), read on 2026-12-16:
    /// a card in Done that the dispatcher did not finish stops being tracked; otherwise the newest unsigned comment after
    /// the ask is an answer that resumes an agent.
    private func tick(listSeen: String?, comments: Data, askAt: Date, phase: inout String) -> String {
        if phase == "stopped" { return "skipped" }
        if listSeen == "l-done" { phase = "stopped"; return "stopped" }
        let rows = (try? JSONSerialization.jsonObject(with: comments) as? [[String: Any]]) ?? []
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let human = rows.filter { r in
            let text = (r["data"] as? [String: Any])?["text"] as? String ?? "", date = (r["date"] as? String).flatMap(f.date(from:)) ?? .distantPast
            return date > askAt && text.firstMatch(of: /^\s*[^|\n]{2,40} \|/) == nil
        }
        return human.isEmpty ? "waiting" : "resumed"
    }

    @Test("F6 S3 AC3 after delivery the dispatcher resumes nothing and asks nothing, also in a tick that began before it") func dispatcherTick() async throws {
        let s = try board(), router = Router(store: s, dispatcher: { nil })
        let askAt = noon.addingTimeInterval(-600)
        var phase = "asking"
        // A tick reads the lists first: the card is still in Needs you. The delivery lands before it reads the comments.
        let seen = try list(s)
        _ = try await performMarkDelivered(try decision(s), reason: "retry", now: noon, steps: steps(router)).get()
        #expect(tick(listSeen: seen, comments: try s.comments("CF-1", limit: 50), askAt: askAt, phase: &phase) == "waiting")
        // The next tick sees Done and stops following the card; later ticks skip it, so no ask is ever posted.
        #expect(tick(listSeen: try list(s), comments: try s.comments("CF-1", limit: 50), askAt: askAt, phase: &phase) == "stopped")
        #expect(tick(listSeen: try list(s), comments: try s.comments("CF-1", limit: 50), askAt: askAt, phase: &phase) == "skipped")
        // The model is not trivially quiet: an unsigned comment from Sergio would have resumed the card.
        var other = "asking"
        try s.comment("CF-1", "go on", by: .user, at: noon.addingTimeInterval(1))
        #expect(tick(listSeen: "l-need", comments: try s.comments("CF-1", limit: 50), askAt: askAt, phase: &other) == "resumed")
    }

    @Test("F6 S3 a tick already in flight can neither resume the card nor ask on it once it is delivered") func tickInFlight() async throws {
        let s = try board(), router = Router(store: s, dispatcher: { nil })
        var d = try decision(s); d.card?.phase = .asking
        // A reply the dispatcher has not taken yet: delivering now would let the tick resume an agent, so it is refused.
        try s.comment("CF-1", "Looks done, close it.", by: .user, at: noon.addingTimeInterval(-60))
        if case .success = await performMarkDelivered(d, reason: "", now: noon, steps: steps(router)) { Issue.record("must wait for the dispatcher") }
        #expect(try list(s) == "l-need")
        // The dispatcher takes it and asks again; now the delivery goes through.
        try s.comment("CF-1", "Dispatcher | Got Sergio's answer; resuming building.", by: .dispatcher, at: noon.addingTimeInterval(-50))
        try s.comment("CF-1", "Dispatcher | Sergio ask: Builder asks: still a no-op. Close it?\nReply with a comment on this card; I pass it on and resume.", by: .dispatcher, at: noon.addingTimeInterval(-40))
        d = try decision(s); d.card?.phase = .asking
        let seen = try list(s) // the tick read the lists before the delivery
        _ = try await performMarkDelivered(d, reason: "", now: noon, steps: steps(router)).get()
        let now1 = try list(s), marked = try s.markedDelivered("CF-1")
        #expect(seen == "l-need" && now1 == "l-done" && marked)
        // What that tick could still try, as the dispatcher: post an ask, an error note, or move the card to resume it.
        let ask = try route(router, CherryWriter().comment(card: "CF-1", text: "Dispatcher | Sergio ask: anything else?"), author: "dispatcher")
        let resume = try route(router, CherryWriter().move(card: "CF-1", toList: "l-build"), author: "dispatcher")
        #expect(ask.status == 403 && resume.status == 403)
        #expect(throws: StoreError.self) { try s.comment("CF-1", "Dispatcher | Dispatcher error 3x while waiting.", by: .dispatcher) }
        #expect(throws: StoreError.self) { try s.move("CF-1", toList: "l-build", by: .dispatcher) }
        let comments = try decodeComments(s.comments("CF-1", limit: 50))
        let now2 = try list(s)
        #expect(latestAsk(comments)?.text.hasPrefix("Builder asks: still a no-op") == true && now2 == "l-done")
        // Moving it back to Ready by hand gives it back to the dispatcher.
        try s.move("CF-1", toList: "l-todo", by: .user)
        #expect(try !s.markedDelivered("CF-1"))
        #expect(try route(router, CherryWriter().comment(card: "CF-1", text: "Dispatcher | Ready: no open questions."), author: "dispatcher").status == 200)
    }

    @Test("F7 only the user makes the combined delivery write; the dispatcher is refused") func onlyUser() throws {
        let s = try board(), router = Router(store: s, dispatcher: { nil })
        let r = try route(router, CherryWriter().move(card: "CF-1", toList: "l-done", ifIn: "l-need", since: nil, comment: "Marked delivered | x"), author: "dispatcher")
        let stayed = try list(s), none = try delivery(s)
        #expect(r.status == 403 && stayed == "l-need" && none.isEmpty)
        // The dispatcher's own moves, without a comment, work as before.
        #expect(try route(router, CherryWriter().move(card: "CF-1", toList: "l-done"), author: "dispatcher").status == 200)
        #expect(try !s.markedDelivered("CF-1")) // not a user delivery, so the dispatcher keeps the card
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
