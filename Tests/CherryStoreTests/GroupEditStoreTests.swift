import Foundation
import Testing
import CherryCore
@testable import CherryStore

// Step 5: rename and delete projects and features, in the store. Every sample is invented.

private let noon = Date(timeIntervalSince1970: 1_796_731_200)
private func tid(_ minutesAgo: Double, _ tail: String) -> String { String(format: "%08x", Int(noon.timeIntervalSince1970 - minutesAgo * 60)) + tail }
private final class Clock: @unchecked Sendable { var t = noon; func tick() -> Date { t += 1; return t } }

/// CF-1 Shop in Ready, CF-2 Shop in Done, CF-3 Blog in To Do, CF-4 Shop in Discarded, CF-5 Shop Building.
private func board() throws -> Store {
    let s = try Store(path: ":memory:", now: Clock().tick)
    _ = try s.importBoard(Data("""
    {"id":"b1","lists":[{"id":"l-todo","name":"To Do","pos":0},{"id":"l-ready","name":"Ready","pos":1},{"id":"l-build","name":"Building","pos":2},
       {"id":"l-done","name":"Done","pos":3},{"id":"l-drop","name":"Discarded","pos":4}],
     "cards":[
      {"id":"\(tid(90, "aaaaaaaaaaaaaaaa"))","shortLink":"Aaaa1111","name":"[Shop] Cart","desc":"Topic: Gift\\nRepo: acme/shop","idList":"l-ready","pos":1},
      {"id":"\(tid(80, "bbbbbbbbbbbbbbbb"))","shortLink":"Bbbb2222","name":"[shop] Old work · done","desc":"Topic: gift","idList":"l-done","pos":2},
      {"id":"\(tid(70, "cccccccccccccccc"))","shortLink":"Cccc3333","name":"[Blog] Post","desc":"Topic: Gift","idList":"l-todo","pos":3},
      {"id":"\(tid(60, "dddddddddddddddd"))","shortLink":"Dddd4444","name":"[Shop] Dropped","desc":"Topic: Search","idList":"l-drop","pos":4},
      {"id":"\(tid(50, "eeeeeeeeeeeeeeee"))","shortLink":"Eeee5555","name":"[Shop] Busy","desc":"Topic: Gift","idList":"l-build","pos":5}]}
    """.utf8), actions: Data("[]".utf8))
    return s
}
private func card(_ s: Store, _ id: String) throws -> [String: Any] { try JSONSerialization.jsonObject(with: s.card(id)) as? [String: Any] ?? [:] }
private func name(_ s: Store, _ id: String) throws -> String? { try card(s, id)["name"] as? String }
private func onBoard(_ s: Store, _ id: String) throws -> [String: Any] {
    let all = try JSONSerialization.jsonObject(with: s.lists()) as? [[String: Any]] ?? []
    return all.flatMap { ($0["cards"] as? [[String: Any]]) ?? [] }.first { $0["id"] as? String == id } ?? [:]
}
private func desc(_ s: Store, _ id: String) throws -> String? { try onBoard(s, id)["desc"] as? String }
private func list(_ s: Store, _ id: String) throws -> String? { (try card(s, id)["list"] as? [String: Any])?["name"] as? String }
private func active(_ s: Store, _ id: String) throws -> String? { try onBoard(s, id)["dateLastActivity"] as? String }
private func post(_ path: String, author: String?, _ json: String) -> HTTPRequest {
    var headers = ["content-type": "application/json"]
    if let author { headers["x-cherry-author"] = author }
    return HTTPRequest(method: "POST", path: path, headers: headers, body: Data(json.utf8))
}

@Suite struct GroupEditStoreTests {
    @Test("R80 renaming a project rewrites every card of it, Done too, without making old cards look active") func renameProject() throws {
        let s = try board(), before = try active(s, "CF-2")
        let changed = try s.renameProject("Shop", to: "Store", by: .user, businesses: [])
        #expect(changed == ["CF-1", "CF-2", "CF-4", "CF-5"])
        #expect(try name(s, "CF-1") == "[Store] Cart" && name(s, "CF-2") == "[Store] Old work · done" && name(s, "CF-3") == "[Blog] Post")
        #expect(try active(s, "CF-2") == before)
        #expect(try s.changes(since: .distantPast).filter { $0.kind == "name" }.count == 4)
    }

    @Test("R80 R82 only the user renames, to a valid name, and Other can't be renamed") func renameRefused() throws {
        let s = try board()
        #expect(throws: StoreError.self) { try s.renameProject("Shop", to: "Store", by: .agent("Root"), businesses: []) }
        #expect(throws: StoreError.self) { try s.renameProject("Shop", to: "St]ore", by: .user, businesses: []) }
        #expect(throws: StoreError.self) { try s.renameProject("Other", to: "Store", by: .user, businesses: []) }
        #expect(throws: StoreError.self) { try s.renameProject("Shop", to: "Garden", by: .user, businesses: ["garden"]) }
        #expect(throws: StoreError.self) { try s.renameProject("Shop", to: "Store", by: .user, businesses: nil) }
        #expect(try name(s, "CF-1") == "[Shop] Cart")
    }

    @Test("R81 renaming a feature rewrites the Topic: line of the cards named, when it names the feature") func renameTopic() throws {
        let s = try board()
        let changed = try s.renameTopic(cards: ["CF-1", "CF-2", "CF-4"], from: "Gift", to: "Vouchers", by: .user)
        #expect(changed == ["CF-1", "CF-2"])
        #expect(try desc(s, "CF-1") == "Topic: Vouchers\nRepo: acme/shop")
        #expect(try desc(s, "CF-3") == "Topic: Gift") // not named
        #expect(try desc(s, "CF-4") == "Topic: Search")
        #expect(throws: StoreError.self) { try s.renameTopic(cards: ["CF-1"], from: "Vouchers", to: "X", by: .dispatcher) }
    }

    @Test("R83 discarding moves every open card named, running ones too, and leaves Done and Discarded") func discard() throws {
        let s = try board()
        let moved = try s.discard(["CF-1", "CF-2", "CF-4", "CF-5"], by: .user)
        #expect(moved == ["CF-1", "CF-5"])
        #expect(try list(s, "CF-1") == "Discarded" && list(s, "CF-5") == "Discarded" && list(s, "CF-2") == "Done")
    }

    @Test("R83 one unknown card refuses all of it") func discardAllOrNothing() throws {
        let s = try board()
        #expect(throws: StoreError.self) { try s.discard(["CF-1", "CF-99"], by: .user) }
        #expect(try list(s, "CF-1") == "Ready")
        #expect(throws: StoreError.self) { try s.discard(["CF-1"], by: .agent("Root")) }
    }

    @Test("R80 R81 R83 the routes need the user as author") func routes() throws {
        let s = try board(), router = Router(store: s, dispatcher: { DispatcherData() }, businesses: { ["garden"] })
        #expect(router.handle(post("agent/projects/rename", author: nil, #"{"from":"Shop","to":"Store"}"#)).status == 400)
        #expect(router.handle(post("agent/projects/rename", author: "dispatcher", #"{"from":"Shop","to":"Store"}"#)).status == 403)
        let r = router.handle(post("agent/projects/rename", author: "user", #"{"from":"Shop","to":"Store"}"#))
        #expect(r.status == 200)
        #expect((try JSONSerialization.jsonObject(with: r.body) as? [String: Any])?["changed"] as? [String] == ["CF-1", "CF-2", "CF-4", "CF-5"])
        #expect(router.handle(post("agent/topics/rename", author: "user", #"{"cards":["CF-3"],"from":"Gift","to":"Post"}"#)).status == 200)
        #expect(try desc(s, "CF-3") == "Topic: Post")
        #expect(router.handle(post("agent/discard", author: "user", #"{"cards":["CF-3"]}"#)).status == 200)
        #expect(try list(s, "CF-3") == "Discarded")
        #expect(router.handle(post("agent/discard", author: "user", #"{"cards":["CF-77"]}"#)).status == 404)
    }

    /// A business the dispatcher takes by title. Invented name: Garden.
    private func gardenBoard() throws -> Store {
        let s = try board()
        _ = try s.createCard(list: "l-todo", name: "[Garden] Water", desc: "Topic: Beds", by: .dispatcher) // CF-6
        _ = try s.createCard(list: "l-done", name: "[Garden] Dig", desc: "", by: .dispatcher)              // CF-7
        return s
    }
    private func names(_ s: Store, shown: Bool) throws -> [String] {
        let all = try JSONSerialization.jsonObject(with: s.lists(shown: shown)) as? [[String: Any]] ?? []
        return all.flatMap { ($0["cards"] as? [[String: Any]]) ?? [] }.compactMap { $0["name"] as? String }.filter { $0.contains("Garden") || $0.contains("Yard") || $0.contains("Patio") }.sorted()
    }

    @Test("R89 renaming a business keeps its titles for the dispatcher and agents, and shows the new name to the app") func businessRename() throws {
        let s = try gardenBoard()
        #expect(try s.renameProject("Garden", to: "Yard", by: .user, businesses: ["garden"]) == ["CF-6", "CF-7"])
        #expect(try names(s, shown: false) == ["[Garden] Dig", "[Garden] Water"])
        #expect(try names(s, shown: true) == ["[Yard] Dig", "[Yard] Water"])
        #expect((try JSONSerialization.jsonObject(with: s.card("CF-6", shown: true)) as? [String: Any])?["name"] as? String == "[Yard] Water")
        #expect(try name(s, "CF-6") == "[Garden] Water")
        // Again, then back to its own name.
        _ = try s.renameProject("Yard", to: "Patio", by: .user, businesses: ["garden"])
        #expect(try names(s, shown: true) == ["[Patio] Dig", "[Patio] Water"])
        _ = try s.renameProject("Patio", to: "Garden", by: .user, businesses: ["garden"])
        #expect(try names(s, shown: true) == ["[Garden] Dig", "[Garden] Water"])
    }

    @Test("R89 a card created under the new name, by anyone, is stored under the business's title") func businessCreate() throws {
        let s = try gardenBoard()
        _ = try s.renameProject("Garden", to: "Yard", by: .user, businesses: ["garden"])
        _ = try s.createCard(list: "l-todo", name: "[Yard] Prune", desc: "", by: .user)
        let made = try s.createFeature([NewFeatureCard(ref: "D1", title: "[Yard] Fence", desc: "Repo: acme/garden\nDepends on: none\n\n## Goal\nx\n## Acceptance criteria\n- a test passes", list: .toDo)], by: .user)
        #expect(try name(s, "CF-8") == "[Garden] Prune")
        #expect(try name(s, made["D1"] ?? "") == "[Garden] Fence")
    }

    @Test("R89 a business's new name can't be another project's, and no project can take it") func businessRefused() throws {
        let s = try gardenBoard()
        #expect(throws: StoreError.self) { try s.renameProject("Garden", to: "Shop", by: .user, businesses: ["garden"]) }
        _ = try s.renameProject("Garden", to: "Yard", by: .user, businesses: ["garden"])
        #expect(throws: StoreError.self) { try s.renameProject("Shop", to: "Yard", by: .user, businesses: ["garden"]) }
        #expect(try names(s, shown: true) == ["[Yard] Dig", "[Yard] Water"])
    }

    @Test("R89 the app sees the new name; the dispatcher, which sends no client header, the old one") func businessRoutes() throws {
        let s = try gardenBoard(), router = Router(store: s, dispatcher: { DispatcherData() }, businesses: { ["garden"] })
        #expect(router.handle(post("agent/projects/rename", author: "user", #"{"from":"Garden","to":"Yard"}"#)).status == 200)
        func board(_ headers: [String: String]) -> String { String(decoding: router.handle(HTTPRequest(method: "GET", path: "1/boards/b1/lists", headers: headers)).body, as: UTF8.self) }
        #expect(board(["x-cherry-client": cherryFlowStoreMarker]).contains("[Yard] Water"))
        #expect(board([:]).contains("[Garden] Water") && !board([:]).contains("[Yard]"))
    }
}
