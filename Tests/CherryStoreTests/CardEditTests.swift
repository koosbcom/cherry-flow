import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
import CherryCore
@testable import CherryStore

// Editing a card's title and text through CherryAgent as the user (CF-236). Every sample is invented.

private let noon = Date(timeIntervalSince1970: 1_796_731_200)
private func tid(_ minutesAgo: Double, _ tail: String) -> String { String(format: "%08x", Int(noon.timeIntervalSince1970 - minutesAgo * 60)) + tail }
private final class Clock: @unchecked Sendable { var t = noon; func tick() -> Date { t += 1; return t } }

private func board() throws -> Store {
    let s = try Store(path: ":memory:", now: Clock().tick)
    _ = try s.importBoard(Data("""
    {"id":"b1","lists":[{"id":"l-todo","name":"To Do","pos":1},{"id":"l-ready","name":"Ready","pos":2},{"id":"l-done","name":"Done","pos":7}],
     "cards":[
      {"id":"\(tid(90, "aaaaaaaaaaaaaaaa"))","shortLink":"Aaaa1111","name":"[Shop] Cart","desc":"Repo: acme/shop\\nOriginal text","idList":"l-todo","pos":1},
      {"id":"\(tid(60, "bbbbbbbbbbbbbbbb"))","shortLink":"Bbbb2222","name":"[Garden] Water","desc":"Repo: acme/garden","idList":"l-todo","pos":2}]}
    """.utf8), actions: Data("[]".utf8))
    return s
}

private func cardJSON(_ s: Store, _ id: String, shown: Bool = false) throws -> [String: Any] {
    try JSONSerialization.jsonObject(with: s.card(id, shown: shown)) as? [String: Any] ?? [:]
}

private func onBoard(_ s: Store, _ id: String, shown: Bool = false) throws -> [String: Any] {
    let all = try JSONSerialization.jsonObject(with: s.lists(shown: shown)) as? [[String: Any]] ?? []
    return all.flatMap { ($0["cards"] as? [[String: Any]]) ?? [] }.first { $0["id"] as? String == id } ?? [:]
}

private func put(_ path: String, query: [String: String] = [:], form: [String: String]? = nil, author: String? = "user", app: Bool = false) -> HTTPRequest {
    var headers: [String: String] = [:]
    if let author { headers["x-cherry-author"] = author }
    if app { headers["x-cherry-client"] = cherryFlowStoreMarker }
    var body = Data()
    if let form {
        headers["content-type"] = "application/x-www-form-urlencoded; charset=utf-8"
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        let encoded = form.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: allowed) ?? $0.value)" }.joined(separator: "&")
        body = Data(encoded.utf8)
    }
    return HTTPRequest(method: "PUT", path: path, query: query, headers: headers, body: body)
}

private func routeRequest(_ router: Router, _ request: URLRequest) throws -> HTTPResponse {
    let x = try #require(agentRoute(request))
    let parts = x.target.split(separator: "?", maxSplits: 1)
    let query = parts.count > 1 ? formDecode(String(parts[1])) : [:]
    let headers = Dictionary(uniqueKeysWithValues: x.headers.map { ($0.key.lowercased(), $0.value) })
    return router.handle(HTTPRequest(method: x.method, path: String(parts[0]), query: query, headers: headers, body: x.body))
}

@Suite struct CardEditTests {
    @Test("Store.setName trims, updates active, logs a title change, and refuses empty or multi-line names") func storeSetName() throws {
        let s = try board()
        let beforeActive = try onBoard(s, "CF-1")["dateLastActivity"] as? String
        let beforeChanges = try s.changes(since: .distantPast).count

        try s.setName("CF-1", "  [Shop] Saved cart  ", by: .user)

        #expect(try cardJSON(s, "CF-1")["name"] as? String == "[Shop] Saved cart")
        #expect(try onBoard(s, "CF-1")["dateLastActivity"] as? String != beforeActive)
        let logged = Array(try s.changes(since: .distantPast).dropFirst(beforeChanges))
        #expect(logged.count == 1)
        #expect(logged.first?.card == "CF-1" && logged.first?.kind == "title" && logged.first?.author == "user" && logged.first?.detail == "[Shop] Saved cart")

        let countAfterValid = try s.changes(since: .distantPast).count
        let activeAfterValid = try onBoard(s, "CF-1")["dateLastActivity"] as? String
        for bad in ["", "   ", "\t  ", "One\nTwo", "One\r\nTwo", "One\n"] {
            let err = #expect(throws: StoreError.self) { try s.setName("CF-1", bad, by: .user) }
            if case .notAllowed = err {} else { Issue.record("Expected .notAllowed for \(bad.debugDescription), got \(String(describing: err))") }
        }
        #expect(try cardJSON(s, "CF-1")["name"] as? String == "[Shop] Saved cart")
        #expect(try onBoard(s, "CF-1")["dateLastActivity"] as? String == activeAfterValid)
        #expect(try s.changes(since: .distantPast).count == countAfterValid)
        #expect(throws: StoreError.noCard("CF-99")) { try s.setName("CF-99", "[Shop] Missing", by: .user) }
    }

    @Test("PUT /1/cards/CF-1 with name changes the title and logs one title change by user; empty or two-line name gets 403") func routeEditName() throws {
        let s = try board()
        let router = Router(store: s, dispatcher: { nil })
        let before = try s.changes(since: .distantPast).count

        let ok = router.handle(put("/1/cards/CF-1", form: ["name": "  [Shop] Checkout & pay  "], author: "user"))
        #expect(ok.status == 200)
        #expect((try JSONSerialization.jsonObject(with: ok.body) as? [String: Any])?["name"] as? String == "[Shop] Checkout & pay")
        #expect(try cardJSON(s, "CF-1")["name"] as? String == "[Shop] Checkout & pay")
        let logged = Array(try s.changes(since: .distantPast).dropFirst(before))
        #expect(logged.count == 1)
        #expect(logged.first?.card == "CF-1" && logged.first?.kind == "title" && logged.first?.author == "user" && logged.first?.detail == "[Shop] Checkout & pay")

        let afterValid = try s.changes(since: .distantPast).count
        // Empty and two-line names return 403 and change nothing (including when sent alongside desc/idList, since name runs first).
        for bad in ["", "   ", "Line 1\nLine 2"] {
            let res = router.handle(put("/1/cards/CF-1", form: ["name": bad, "desc": "Should not apply", "idList": "l-ready"], author: "user"))
            #expect(res.status == 403)
        }
        #expect(try cardJSON(s, "CF-1")["name"] as? String == "[Shop] Checkout & pay")
        #expect(try onBoard(s, "CF-1")["desc"] as? String == "Repo: acme/shop\nOriginal text")
        #expect(try onBoard(s, "CF-1")["idList"] as? String == "l-todo")
        #expect(try s.changes(since: .distantPast).count == afterValid)
    }

    @Test("PUT /1/cards/CF-1 requires X-Cherry-Author and at least one of idList, name or desc") func routeGuards() throws {
        let s = try board()
        let router = Router(store: s, dispatcher: { nil })
        let before = try s.changes(since: .distantPast).count

        let noAuthorName = router.handle(put("/1/cards/CF-1", form: ["name": "[Shop] Unsigned"], author: nil))
        let noAuthorDesc = router.handle(put("/1/cards/CF-1", form: ["desc": "Unsigned"], author: nil))
        #expect(noAuthorName.status == 400 && noAuthorDesc.status == 400)

        let empty = router.handle(put("/1/cards/CF-1", author: "user"))
        #expect(empty.status == 400)
        #expect((try JSONSerialization.jsonObject(with: empty.body) as? [String: Any])?["error"] as? String == "Nothing to change: send idList, name or desc.")

        #expect(try cardJSON(s, "CF-1")["name"] as? String == "[Shop] Cart")
        #expect(try onBoard(s, "CF-1")["desc"] as? String == "Repo: acme/shop\nOriginal text")
        #expect(try s.changes(since: .distantPast).count == before)
    }

    @Test("Renamed project keeps its stored project name on edit; desc still changes text and order is name, desc, idList") func renamedProjectAndOrder() throws {
        let s = try board()
        _ = try s.renameProject("Garden", to: "Yard", by: .user, businesses: ["garden"])
        let router = Router(store: s, dispatcher: { nil })
        let before = try s.changes(since: .distantPast).count

        // App sends the shown project name [Yard]; store keeps [Garden] for the dispatcher and shows [Yard] to the app.
        let res = router.handle(put("/1/cards/CF-2", form: ["name": "[Yard] Water the beds", "desc": "Repo: acme/garden\nUpdated text", "idList": "l-ready"], author: "user", app: true))
        #expect(res.status == 200)
        #expect((try JSONSerialization.jsonObject(with: res.body) as? [String: Any])?["name"] as? String == "[Yard] Water the beds")
        #expect(try cardJSON(s, "CF-2", shown: false)["name"] as? String == "[Garden] Water the beds")
        #expect(try cardJSON(s, "CF-2", shown: true)["name"] as? String == "[Yard] Water the beds")
        #expect(try onBoard(s, "CF-2")["desc"] as? String == "Repo: acme/garden\nUpdated text")
        #expect(try onBoard(s, "CF-2")["idList"] as? String == "l-ready")

        let logged = Array(try s.changes(since: .distantPast).dropFirst(before))
        #expect(logged.map(\.kind) == ["title", "description", "move"])
        #expect(logged.allSatisfy { $0.author == "user" && $0.card == "CF-2" })
        #expect(logged.first?.detail == "[Garden] Water the beds")
    }

    @Test("agentRoute(CherryWriter().edit(...)) applies title and text edits as user") func writerThroughRouter() throws {
        let s = try board()
        let router = Router(store: s, dispatcher: { nil })
        let w = CherryWriter()
        let before = try s.changes(since: .distantPast).count

        let titleReply = try routeRequest(router, w.edit(card: "CF-1", name: "[Shop] Cart & wishlist"))
        #expect(titleReply.status == 200)
        #expect(try cardJSON(s, "CF-1")["name"] as? String == "[Shop] Cart & wishlist")
        #expect(try onBoard(s, "CF-1")["desc"] as? String == "Repo: acme/shop\nOriginal text")

        let descReply = try routeRequest(router, w.edit(card: "CF-1", desc: "Repo: acme/shop\nLine 1 & Line 2"))
        #expect(descReply.status == 200)
        #expect(try cardJSON(s, "CF-1")["name"] as? String == "[Shop] Cart & wishlist")
        #expect(try onBoard(s, "CF-1")["desc"] as? String == "Repo: acme/shop\nLine 1 & Line 2")

        let logged = Array(try s.changes(since: .distantPast).dropFirst(before))
        #expect(logged.map(\.kind) == ["title", "description"])
        #expect(logged.allSatisfy { $0.author == "user" && $0.card == "CF-1" })
    }

    @Test("PUT with an invalid idList rolls back title and desc so card and change log stay untouched") func atomicPutOnBadList() throws {
        let s = try board()
        let router = Router(store: s, dispatcher: { nil })
        let before = try s.changes(since: .distantPast).count
        let beforeActive = try onBoard(s, "CF-1")["dateLastActivity"] as? String

        let res = router.handle(put("/1/cards/CF-1", form: ["name": "[Shop] Should roll back", "desc": "Should roll back", "idList": "l-nope"], author: "user"))
        #expect(res.status == 404)
        #expect(try cardJSON(s, "CF-1")["name"] as? String == "[Shop] Cart")
        #expect(try onBoard(s, "CF-1")["desc"] as? String == "Repo: acme/shop\nOriginal text")
        #expect(try onBoard(s, "CF-1")["idList"] as? String == "l-todo")
        #expect(try onBoard(s, "CF-1")["dateLastActivity"] as? String == beforeActive)
        #expect(try s.changes(since: .distantPast).count == before)
    }

    @Test("Titles containing a NUL byte are rejected with 403 and leave card and change log untouched") func rejectsNulInTitle() throws {
        let s = try board()
        let router = Router(store: s, dispatcher: { nil })
        let w = CherryWriter()
        let before = try s.changes(since: .distantPast).count
        let beforeActive = try onBoard(s, "CF-1")["dateLastActivity"] as? String

        for bad in ["\0", "\0[Shop] Hidden", "[Shop] Before\0After", "[Shop] Trailing\0", "\0\u{0301}Combining"] {
            let err = #expect(throws: StoreError.self) { try s.setName("CF-1", bad, by: .user) }
            if case .notAllowed = err {} else { Issue.record("Expected .notAllowed for \(bad.debugDescription), got \(String(describing: err))") }
            #expect(router.handle(put("/1/cards/CF-1", form: ["name": bad], author: "user")).status == 403)
            #expect(try routeRequest(router, w.edit(card: "CF-1", name: bad)).status == 403)
        }
        #expect(try cardJSON(s, "CF-1")["name"] as? String == "[Shop] Cart")
        #expect(try onBoard(s, "CF-1")["desc"] as? String == "Repo: acme/shop\nOriginal text")
        #expect(try onBoard(s, "CF-1")["dateLastActivity"] as? String == beforeActive)
        #expect(try s.changes(since: .distantPast).count == before)
    }
}
