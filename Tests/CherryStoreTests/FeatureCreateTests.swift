import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
import CherryCore
@testable import CherryStore

// Spec: specs/step-4-new-feature.md, part C. Every sample is invented.

private let noon = Date(timeIntervalSince1970: 1_796_731_200)
private func tid(_ minutesAgo: Double, _ tail: String) -> String { String(format: "%08x", Int(noon.timeIntervalSince1970 - minutesAgo * 60)) + tail }
private final class Clock: @unchecked Sendable { var t = noon; func tick() -> Date { t += 1; return t } }

/// A board with one existing card, CF-1.
private func board() throws -> Store {
    let s = try Store(path: ":memory:", now: Clock().tick)
    _ = try s.importBoard(Data("""
    {"id":"b1","lists":[{"id":"l-back","name":"Backlog","pos":0},{"id":"l-todo","name":"To Do","pos":1},{"id":"l-ready","name":"Ready","pos":2}],
     "cards":[{"id":"\(tid(90, "aaaaaaaaaaaaaaaa"))","shortLink":"Aaaa1111","name":"[Shop] Existing","desc":"Repo: acme/shop","idList":"l-ready","pos":1}]}
    """.utf8), actions: Data("[]".utf8))
    return s
}
private func afterImport(_ s: Store) throws -> Date { try s.changes(since: .distantPast).last?.at ?? noon }
private func cardCount(_ s: Store) throws -> Int { try s.db.query("SELECT COUNT(*) FROM cards").first?[0].int.map(Int.init) ?? -1 }
private func desc(_ s: Store, _ id: String) throws -> String? {
    let all = try JSONSerialization.jsonObject(with: s.lists()) as? [[String: Any]] ?? []
    return all.flatMap { ($0["cards"] as? [[String: Any]]) ?? [] }.first { $0["id"] as? String == id }?["desc"] as? String
}
private func listOf(_ s: Store, _ id: String) throws -> String? {
    ((try JSONSerialization.jsonObject(with: s.card(id)) as? [String: Any])?["list"] as? [String: Any])?["name"] as? String
}

/// A card that passes the To Do checks.
private func good(_ ref: String, dependsOn: String = "none", title: String? = nil, list: ListKind = .toDo) -> NewFeatureCard {
    NewFeatureCard(ref: ref, title: title ?? "[Shop] Step \(ref)", desc: """
    Topic: Gift cards
    Type: build
    Repo: acme/shop · Path: Sources · Spec: none
    Depends on: \(dependsOn)

    ## Goal
    Do \(ref).
    ## Acceptance criteria
    - a test passes
    """, list: list)
}
/// A card the To Do checks refuse: no acceptance criteria.
private func noCriteria(_ ref: String, dependsOn: String) -> NewFeatureCard {
    NewFeatureCard(ref: ref, title: "[Shop] Step \(ref)", desc: "Topic: Gift cards\nRepo: acme/shop\nDepends on: \(dependsOn)\n\n## Goal\nNothing to check.", list: .toDo)
}
private func plan() -> [NewFeatureCard] {
    [good("D1"), good("D2", dependsOn: "D1 {{D1}}, D1 CF-1"), good("D3", dependsOn: "D1 {{D1}}, D2 {{D2}}")]
}
private func refusedPlan() -> [NewFeatureCard] {
    [good("D1"), good("D2", dependsOn: "D1 {{D1}}"), noCriteria("D3", dependsOn: "D2 {{D2}}"), good("D4", dependsOn: "D3 {{D3}}")]
}
private func req(_ path: String, author: String?, json: String) -> HTTPRequest {
    var headers = ["content-type": "application/json"]
    if let author { headers["x-cherry-author"] = author }
    return HTTPRequest(method: "POST", path: path, headers: headers, body: Data(json.utf8))
}
private func object(_ r: HTTPResponse) -> [String: Any]? { try? JSONSerialization.jsonObject(with: r.body) as? [String: Any] }
private func json(_ cards: [NewFeatureCard]) throws -> String { String(decoding: try JSONEncoder().encode(["cards": cards]), as: UTF8.self) }

@Suite struct FeatureCreateTests {
    @Test("R72.a cards are created in order, each placeholder resolved with the ids made so far") func createsInOrder() throws {
        let s = try board()
        let made = try s.createFeature(plan(), by: .user)
        #expect(made == ["D1": "CF-2", "D2": "CF-3", "D3": "CF-4"])
        #expect(try desc(s, "CF-3")?.contains("Depends on: D1 CF-2, D1 CF-1") == true)
        #expect(try desc(s, "CF-4")?.contains("Depends on: D1 CF-2, D2 CF-3") == true)
        #expect(try desc(s, "CF-4")?.contains("{{") == false)
        #expect(try listOf(s, "CF-2") == "To Do" && listOf(s, "CF-4") == "To Do")
    }

    @Test("R72.a a Backlog card skips the To Do checks") func backlogCard() throws {
        let s = try board()
        let made = try s.createFeature([good("D1"), NewFeatureCard(ref: "D2", title: "An idea", desc: "after {{D1}}", list: .backlog)], by: .user)
        #expect(made["D2"] == "CF-3")
        #expect(try listOf(s, "CF-3") == "Backlog" && desc(s, "CF-3") == "after CF-2")
    }

    @Test("R72.a a refused third card rolls everything back and names that card") func rollsBack() throws {
        let s = try board()
        let since = try afterImport(s), before = try cardCount(s)
        #expect { try s.createFeature(refusedPlan(), by: .user) } throws: { e in
            guard case .notAllowed(let why) = e as? StoreError else { return false }
            return why.hasPrefix("D3: ") && why.contains("Acceptance criteria")
        }
        #expect(try cardCount(s) == before) // zero new cards
        #expect(try s.changes(since: since).isEmpty) // zero change-log rows
        // The store still works and numbers the next card as if nothing happened.
        #expect(try s.createFeature([good("D1")], by: .user) == ["D1": "CF-2"])
    }

    @Test("R72.a a placeholder to a ref not yet created is a refusal") func forwardPlaceholder() throws {
        let s = try board()
        let since = try afterImport(s)
        #expect { try s.createFeature([good("D1", dependsOn: "D2 {{D2}}"), good("D2")], by: .user) } throws: { e in
            guard case .notAllowed(let why) = e as? StoreError else { return false }
            return why.hasPrefix("D1: ") && why.contains("{{D2}}")
        }
        #expect { try s.createFeature([good("D1"), good("D2", dependsOn: "D9 {{D9}}")], by: .user) } throws: { e in
            guard case .notAllowed(let why) = e as? StoreError else { return false }
            return why.hasPrefix("D2: ") && why.contains("{{D9}}")
        }
        #expect(try s.changes(since: since).isEmpty)
    }

    @Test("R72.a refs are unique, lists are To Do or Backlog, and a feature has cards") func shape() throws {
        let s = try board()
        #expect { try s.createFeature([good("D1"), good("D1")], by: .user) } throws: { ($0 as? StoreError).map { if case .notAllowed(let w) = $0 { w.hasPrefix("D1: ") } else { false } } == true }
        #expect { try s.createFeature([good("D1", list: .ready)], by: .user) } throws: { ($0 as? StoreError).map { if case .notAllowed(let w) = $0 { w.hasPrefix("D1: ") } else { false } } == true }
        #expect(throws: StoreError.self) { try s.createFeature([], by: .user) }
        #expect(try cardCount(s) == 1)
    }

    @Test("R72.b only the user may create a feature, not agents or the dispatcher") func userOnly() throws {
        let s = try board()
        for who in [Author.agent("Shop Planner"), .dispatcher] {
            #expect { try s.createFeature(plan(), by: who) } throws: { e in if case .notAllowed = e as? StoreError { true } else { false } }
        }
        #expect(try cardCount(s) == 1)
    }

    @Test("R72.b every card is logged as a creation by the user") func logged() throws {
        let s = try board()
        let since = try afterImport(s)
        _ = try s.createFeature(plan(), by: .user)
        let rows = try s.changes(since: since)
        #expect(rows.map(\.card) == ["CF-2", "CF-3", "CF-4"])
        #expect(rows.allSatisfy { $0.kind == "create" && $0.author == "user" })
        #expect(rows.map(\.detail) == ["[Shop] Step D1", "[Shop] Step D2", "[Shop] Step D3"])
    }

    @Test("R72.c POST agent/features creates the cards and replies with their ids") func route() throws {
        let s = try board(), r = Router(store: s, dispatcher: { nil })
        let res = r.handle(req("/agent/features", author: "user", json: try json(plan())))
        #expect(res.status == 200)
        #expect(object(res)?["created"] as? [String: String] == ["D1": "CF-2", "D2": "CF-3", "D3": "CF-4"])
    }

    @Test("R72.c a refusal is 403 naming the card, and creates nothing") func routeRefusal() throws {
        let s = try board(), r = Router(store: s, dispatcher: { nil })
        let since = try afterImport(s)
        let res = r.handle(req("/agent/features", author: "user", json: try json(refusedPlan())))
        #expect(res.status == 403)
        #expect(object(res)?["card"] as? String == "D3")
        #expect((object(res)?["error"] as? String)?.contains("Acceptance criteria") == true)
        #expect(try cardCount(s) == 1 && s.changes(since: since).isEmpty)
        #expect(r.handle(req("/agent/features", author: "dispatcher", json: try json(plan()))).status == 403)
        #expect(r.handle(req("/agent/features", author: nil, json: try json(plan()))).status == 400)
        #expect(r.handle(req("/agent/features", author: "user", json: #"{"cards":[{"ref":"D1"}]}"#)).status == 400)
        #expect(r.handle(req("/agent/features", author: "user", json: #"{"cards":[{"ref":"D1","title":"x","desc":"","list":"Nowhere"}]}"#)).status == 400)
        #expect(try cardCount(s) == 1)
    }

    @Test("R72.d the app's createFeature request goes through CherryAgent, and its reply and refusal decode") func appRequest() throws {
        let s = try board(), router = Router(store: s, dispatcher: { nil })
        func send(_ r: URLRequest) throws -> (Int, Data) {
            let x = try #require(agentRoute(r))
            #expect(x.method == "POST" && x.target == "/agent/features" && x.headers["X-Cherry-Author"] == "user")
            let res = router.handle(HTTPRequest(method: x.method, path: x.target, headers: Dictionary(uniqueKeysWithValues: x.headers.map { ($0.key.lowercased(), $0.value) }), body: x.body))
            return (res.status, res.body)
        }
        let w = CherryWriter()
        let (refusedStatus, refusedBody) = try send(w.createFeature(cards: refusedPlan()))
        #expect(refusedStatus == 403)
        guard case .refused(let card, let message) = try #require(decodeFeatureCreation(refusedBody)) else { Issue.record("not a refusal"); return }
        #expect(card == "D3" && message.contains("Acceptance criteria"))
        let (status, body) = try send(w.createFeature(cards: plan()))
        #expect(status == 200)
        #expect(decodeFeatureCreation(body) == .created(["D1": "CF-2", "D2": "CF-3", "D3": "CF-4"]))
        #expect(decodeFeatureCreation(Data(#"{"error":"The database failed: busy"}"#.utf8)) == .refused(card: nil, message: "The database failed: busy"))
        #expect(decodeFeatureCreation(Data("not json".utf8)) == nil)
    }

    @Test("R72.d a NewFeatureCard is sent with its list by name") func cardJSON() throws {
        let data = try JSONEncoder().encode(NewFeatureCard(ref: "D1", title: "[Shop] x", desc: "y", list: .toDo))
        let o = try JSONSerialization.jsonObject(with: data) as? [String: String]
        #expect(o == ["ref": "D1", "title": "[Shop] x", "desc": "y", "list": "To Do"])
        #expect(try JSONDecoder().decode(NewFeatureCard.self, from: data) == NewFeatureCard(ref: "D1", title: "[Shop] x", desc: "y", list: .toDo))
    }

    @Test("Fix 4 only {{Dn}} is a placeholder: other braces in a card are created as written") func otherBracesKept() throws {
        let s = try board()
        var d2 = good("D2", dependsOn: "D1 {{D1}}")
        d2.desc += "\n- the version reads {{version}} from the template\n- CI uses ${{github.ref}}"
        let made = try s.createFeature([good("D1"), d2], by: .user)
        let id1 = try #require(made["D1"]), id2 = try #require(made["D2"])
        let text = try #require(try desc(s, id2))
        #expect(text.contains("Depends on: D1 \(id1)"))
        #expect(text.contains("{{version}}") && text.contains("${{github.ref}}"))
    }
}
