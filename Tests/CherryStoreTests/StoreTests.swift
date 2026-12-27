import Foundation
import Testing
import CherryCore
@testable import CherryStore

// Every sample here is invented. Spec: specs/step-3a-store.md.

private let noon = Date(timeIntervalSince1970: 1_796_731_200) // 2026-12-08 12:00 UTC
private func ago(_ minutes: Double) -> Date { noon.addingTimeInterval(-minutes * 60) }
private func obj(_ d: Data) throws -> Any { try JSONSerialization.jsonObject(with: d) }
private func iso(_ d: Date) -> String { let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]; return f.string(from: d) }

/// Trello ids start with the creation time in seconds, as 8 hex digits.
private func tid(_ minutesAgo: Double, _ tail: String) -> String { String(format: "%08x", Int(ago(minutesAgo).timeIntervalSince1970)) + tail }

private let export = """
{"id":"b0000000000000000000beef","name":"Board",
 "lists":[{"id":"l-todo","name":"To Do","closed":false,"pos":2},{"id":"l-back","name":"Backlog","closed":false,"pos":1},
          {"id":"l-need","name":"Needs Sergio","closed":false,"pos":6},{"id":"l-done","name":"Done","closed":false,"pos":7},
          {"id":"l-old","name":"Doing","closed":true,"pos":9}],
 "labels":[{"id":"lab1","name":"PI-33","color":"green"}],
 "cards":[
  {"id":"\(tid(300, "aaaaaaaaaaaaaaaa"))","shortLink":"Aaaa1111","name":"[Storefront] Second made","desc":"Repo: acme/storefront\\nDepends on: D1 Bbbb2222 merged","idList":"l-todo","pos":5,"idLabels":["lab1"],"closed":false},
  {"id":"\(tid(600, "bbbbbbbbbbbbbbbb"))","shortLink":"Bbbb2222","name":"[Storefront] First made","desc":"Repo: acme/storefront","idList":"l-done","pos":1,"idLabels":[],"closed":false},
  {"id":"\(tid(100, "cccccccccccccccc"))","shortLink":"Cccc3333","name":"[Storefront] Archived","desc":"","idList":"l-old","pos":1,"idLabels":[],"closed":true},
  {"id":"\(tid(50, "dddddddddddddddd"))","shortLink":"Dddd4444","name":"[Storefront] Asking","desc":"Repo: acme/storefront","idList":"l-need","pos":1,"idLabels":[],"closed":false}
 ]}
"""
private func actions() -> String {
    let a = tid(300, "aaaaaaaaaaaaaaaa"), d = tid(50, "dddddddddddddddd")
    return """
    [{"type":"commentCard","date":"\(iso(ago(20)))","data":{"text":"looks fine","card":{"id":"\(a)"}}},
     {"type":"commentCard","date":"\(iso(ago(30)))","data":{"text":"Dispatcher | moved to To Do","card":{"id":"\(a)"}}},
     {"type":"commentCard","date":"\(iso(ago(10)))","data":{"text":"Dispatcher | Sergio ask: Verifier run failed: error. Reply anything to re-run verification.\\nReply with a comment on this card; I pass it on and resume.","card":{"id":"\(d)"}}}]
    """
}
private func imported() throws -> Store {
    let s = try Store(path: ":memory:", now: { noon })
    _ = try s.importBoard(Data(export.utf8), actions: Data(actions().utf8))
    return s
}

@Suite struct StoreTests {
    @Test("S1 CF ids in creation order, aliases, and the dispatcher's short id") func ids() throws {
        let s = try imported()
        #expect(try s.resolve("CF-1")?.short == "Bbbb2222") // made first
        #expect(try s.resolve("Aaaa1111")?.cf == "CF-2")
        #expect(try s.resolve(tid(300, "aaaaaaaaaaaaaaaa"))?.cf == "CF-2")
        #expect(try s.resolve("nope") == nil)
        let made = try obj(s.createCard(list: "l-back", name: "[Storefront] New", desc: "", by: .user)) as? [String: Any]
        #expect(made?["id"] as? String == "CF-5" && made?["shortLink"] as? String == "CF-5")
        #expect(try s.resolve("CF-5")?.short == "CF-5")
    }

    @Test("S2 reads have the shape the dispatcher expects") func reads() throws {
        let s = try imported()
        let lists = try #require(try obj(s.lists()) as? [[String: Any]])
        #expect(lists.map { $0["name"] as? String } == ["Backlog", "To Do", "Needs Sergio", "Done"]) // closed list left out, by position
        let todo = try #require(lists[1]["cards"] as? [[String: Any]])
        #expect(todo.count == 1)
        let c = todo[0]
        #expect(c["id"] as? String == "CF-2" && c["shortLink"] as? String == "Aaaa1111" && c["idList"] as? String == "l-todo")
        #expect(c["shortUrl"] as? String == "cherryflow://card/CF-2" && (c["idLabels"] as? [String]) == ["lab1"] && c["idBoard"] as? String != nil)
        #expect((c["desc"] as? String)?.contains("Depends on: D1 Bbbb2222 merged") == true) // not rewritten
        let one = try #require(try obj(s.card("Bbbb2222")) as? [String: Any])
        #expect(one["closed"] as? Bool == false && one["shortLink"] as? String == "Bbbb2222" && (one["list"] as? [String: Any])?["name"] as? String == "Done")
        let archived = try #require(try obj(s.card("Cccc3333")) as? [String: Any])
        #expect(archived["closed"] as? Bool == true)
        let comments = try decodeComments(s.comments("CF-2"))
        #expect(comments.map(\.text) == ["looks fine", "Dispatcher | moved to To Do"]) // newest first
        #expect(comments.first?.at == ago(20))
        for n in 0..<60 { try s.comment("CF-2", "note \(n)", by: .dispatcher) }
        #expect(try decodeComments(s.comments("CF-2")).count == 50)
    }

    @Test("S3 writes go to existing places and record who made them") func writes() throws {
        let s = try imported()
        try s.move("CF-2", toList: "l-need", by: .dispatcher)
        let lists = try #require(try obj(s.lists()) as? [[String: Any]])
        let need = try #require(lists.first { $0["name"] as? String == "Needs Sergio" }?["cards"] as? [[String: Any]])
        #expect(need.first?["id"] as? String == "CF-2") // on top
        try s.setDesc("CF-2", "Repo: acme/storefront\nnew", by: .dispatcher)
        try s.label("CF-2", "blocked:env", color: "red", by: .dispatcher)
        try s.label("CF-2", "blocked:env", color: "red", by: .dispatcher)
        let c = try #require(try obj(s.lists()) as? [[String: Any]]).flatMap { ($0["cards"] as? [[String: Any]]) ?? [] }.first { $0["id"] as? String == "CF-2" }
        #expect((c?["idLabels"] as? [String])?.count == 2 && c?["desc"] as? String == "Repo: acme/storefront\nnew")
        #expect(throws: StoreError.noList("l-nope")) { try s.move("CF-2", toList: "l-nope", by: .dispatcher) }
        #expect(throws: StoreError.noCard("CF-99")) { try s.comment("CF-99", "x", by: .user) }
        try s.comment("CF-2", "go on", by: .agent("Shop Planner"))
        #expect(try s.changes(since: ago(1)).last?.author == "agent:Shop Planner")
    }

    @Test("S4 agents create tasks in To Do or Backlog only, and answer only harmless asks with the store's own words") func agents() throws {
        let s = try imported()
        let good = "Repo: acme/storefront\nDepends on: D1 CF-1 merged\n\n## Acceptance criteria\n- tests pass"
        let id = try s.createTask(.toDo, title: "[Storefront] Add a field", desc: good, agent: "Shop Planner")
        #expect(id == "CF-5")
        #expect(throws: StoreError.notAllowed("Agents can create tasks in To Do or Backlog only.")) { try s.createTask(.ready, title: "[Storefront] x", desc: good, agent: "a") }
        for (desc, missing) in [("Depends on: none\n## Acceptance criteria\n- x", "Repo:"), ("Repo: acme/x\nDepends on: none", "## Acceptance criteria"),
                                ("Repo: acme/x\n## Acceptance criteria\n- x", "Depends on:"), ("Repo: acme/x\nDepends on: D1 Zzzz9999 merged\n## Acceptance criteria\n- x", "Zzzz9999")] {
            #expect { try s.createTask(.toDo, title: "[Storefront] x", desc: desc, agent: "a") } throws: { ($0 as? StoreError)?.message.contains(missing) == true }
        }
        #expect { try s.createTask(.toDo, title: "No project", desc: good, agent: "a") } throws: { ($0 as? StoreError)?.message.contains("[Project]") == true }
        #expect { try s.createTask(.toDo, title: "[Storefront] x", desc: good + String(repeating: "x", count: 8_000), agent: "a") } throws: { ($0 as? StoreError)?.message.contains("8,000") == true }
        #expect(try s.createTask(.backlog, title: "An idea", desc: "", agent: "a") == "CF-6") // Backlog takes anything

        let asking = DispatcherData(cards: ["CF-4": CardState(shortLink: "Dddd4444", repo: "acme/storefront", phase: .asking, phaseAt: ago(10), askAt: ago(10))])
        let reply = try s.answer("Dddd4444", agent: "root", dispatcher: asking)
        #expect(reply == "Retry from where you stopped.")
        let last = try decodeComments(s.comments("CF-4")).first
        #expect(last?.text == reply && !(last?.text.contains("|") ?? true))
        #expect(throws: StoreError.self) { try s.answer("CF-4", agent: "root", dispatcher: asking) } // already answered

        try s.comment("CF-4", "Dispatcher | Sergio ask: approve to ship. Verifier PASS on 1a2b3c4.", by: .dispatcher, at: noon.addingTimeInterval(60))
        let merge = DispatcherData(cards: ["CF-4": CardState(shortLink: "Dddd4444", repo: "acme/storefront", phase: .asking, phaseAt: noon.addingTimeInterval(60), askAt: noon.addingTimeInterval(60))])
        #expect { try s.answer("CF-4", agent: "root", dispatcher: merge) } throws: { ($0 as? StoreError)?.message.contains("Sergio") == true }
    }

    @Test("S5 the import takes everything once and counts it") func importing() throws {
        let s = try Store(path: ":memory:", now: { noon })
        let counts = try s.importBoard(Data(export.utf8), actions: Data(actions().utf8))
        #expect(counts == ["To Do": 1, "Done": 1, "Needs Sergio": 1, "Doing": 1])
        #expect(throws: StoreError.notEmpty) { try s.importBoard(Data(export.utf8), actions: Data(actions().utf8)) }
        let authors = try s.changes(since: .distantPast).filter { $0.kind == "comment" }.map(\.author)
        #expect(Set(authors) == ["import:human", "import:bot"])
    }

    @Test("S6 the change report lists every write since a moment, oldest first") func report() throws {
        var clock = noon
        let s = try Store(path: ":memory:", now: { clock })
        _ = try s.importBoard(Data(export.utf8), actions: Data(actions().utf8))
        let cut = noon.addingTimeInterval(1)
        clock = noon.addingTimeInterval(10); try s.move("CF-2", toList: "l-done", by: .dispatcher)
        clock = noon.addingTimeInterval(20); try s.comment("CF-3", "retry", by: .user)
        clock = noon.addingTimeInterval(30); _ = try s.createCard(list: "l-need", name: "[Storefront] Access needed", desc: "", by: .dispatcher)
        let r = try s.changes(since: cut)
        #expect(r.map(\.kind) == ["move", "comment", "create"])
        #expect(r[0].card == "CF-2" && r[0].detail.contains("Done") && r[1].author == "user" && r[1].detail == "retry")
    }

    @Test("S7 state.json keys become CF ids, nothing else changes") func state() throws {
        let s = try imported()
        let a = tid(300, "aaaaaaaaaaaaaaaa")
        let old = #"{"cards":{"\#(a)":{"shortLink":"Aaaa1111","phase":"asking","pr":"https://github.com/acme/storefront/pull/7"},"ffffffffffffffffffffffff":{"shortLink":"Gone0000","phase":"done"}},"groom":{"\#(a)":{"waiting":true}},"depleted":{"gemini":1}}"#
        let (new, unknown) = try rewriteState(Data(old.utf8), store: s)
        let root = try #require(try obj(new) as? [String: Any])
        let cards = try #require(root["cards"] as? [String: Any])
        #expect(Set(cards.keys) == ["CF-2", "ffffffffffffffffffffffff"])
        let c = try #require(cards["CF-2"] as? [String: Any])
        #expect(c["shortLink"] as? String == "Aaaa1111" && c["pr"] as? String == "https://github.com/acme/storefront/pull/7")
        #expect(Set(((root["groom"] as? [String: Any]) ?? [:]).keys) == ["CF-2"])
        #expect((root["depleted"] as? [String: Any])?["gemini"] as? Int == 1 && unknown == ["ffffffffffffffffffffffff"])
    }
}
