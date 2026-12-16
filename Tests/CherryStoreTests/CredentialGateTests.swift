import Foundation
import Testing
import CherryCore
@testable import CherryStore

// CF-304: CherryAgent keeps in To Do a card that asks for a credential name the project has not saved yet. Every sample is invented.

private struct Gate {
    let store: Store, router: Router, index: CredentialIndex, folder: URL

    init(importing extra: String = "") throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("cf304-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = credentialIndexURL(home: folder)
        index = CredentialIndex(url: url)
        store = try Store(path: ":memory:", credentialIndex: url)
        let board = #"{"id":"board1","lists":[{"id":"l-todo","name":"To Do","pos":1},{"id":"l-doing","name":"Doing","pos":2}],"cards":[\#(extra)]}"#
        _ = try store.importBoard(Data(board.utf8), actions: Data("[]".utf8))
        router = Router(store: store, dispatcher: { nil })
    }

    func card(_ needs: String) throws -> String {
        let made = try JSONSerialization.jsonObject(with: store.createCard(list: "l-todo", name: "[Orchard] Pick apples", desc: "Repo: acme/orchard\nNeeds access: \(needs)", by: .dispatcher)) as? [String: Any]
        return made?["id"] as? String ?? ""
    }

    func toDoing(_ id: String) -> HTTPResponse {
        router.handle(HTTPRequest(method: "PUT", path: "/1/cards/\(id)", query: ["idList": "l-doing", "pos": "top"], headers: ["x-cherry-author": "dispatcher"]))
    }

    func listName(_ id: String) throws -> String? {
        let card = try JSONSerialization.jsonObject(with: store.card(id)) as? [String: Any]
        return (card?["list"] as? [String: Any])?["name"] as? String
    }

    /// A card imported from Trello, whose shortLink is not its CF id.
    static let importedCard = #"{"id":"5f00000000000000000000aa","shortLink":"Orch1234","name":"[Orchard] Prune trees","desc":"Needs access: PRUNE_KEY","idList":"l-todo","pos":9}"#
    func imported() throws -> String {
        return (try JSONSerialization.jsonObject(with: store.card("Orch1234")) as? [String: Any])?["id"] as? String ?? ""
    }

    func waiting() throws -> [[String: Any]] {
        let r = router.handle(HTTPRequest(method: "GET", path: "/agent/credentials/waiting"))
        #expect(r.status == 200)
        return try JSONSerialization.jsonObject(with: r.body) as? [[String: Any]] ?? []
    }
}

private func error(_ r: HTTPResponse) -> String? { (try? JSONSerialization.jsonObject(with: r.body) as? [String: Any])?["error"] as? String }

@Suite struct CredentialGateTests {
    @Test("T1 espera") func waits() throws {
        let g = try Gate(), id = try g.card("API_TESTE")
        let r = g.toDoing(id)
        #expect(r.status == 409)
        #expect(error(r) == "Waits for access: API_TESTE (a Cherry Flow credential not saved for Orchard yet).")
        #expect(try g.listName(id) == "To Do")
        // Any author: the user's move waits too.
        let user = g.router.handle(HTTPRequest(method: "PUT", path: "/1/cards/\(id)", query: ["idList": "l-doing"], headers: ["x-cherry-author": "user"]))
        let after = try g.listName(id)
        #expect(user.status == 409 && after == "To Do")
    }

    @Test("T1b NUL na descrição não fura a espera") func nulInDesc() throws {
        let g = try Gate(), id = try g.card("none")
        // Whole, the line reads one invalid item; cut at the NUL as SQLite stores it, it asks for API_TESTE.
        let desc = "Needs access: API_TESTE\u{0}x"
        #expect(credentialNeeds(desc: desc).isEmpty)
        let body = "idList=l-doing&desc=" + desc.addingPercentEncoding(withAllowedCharacters: .alphanumerics)!
        let r = g.router.handle(HTTPRequest(method: "PUT", path: "/1/cards/\(id)", headers: ["x-cherry-author": "dispatcher", "content-type": "application/x-www-form-urlencoded"], body: Data(body.utf8)))
        #expect(r.status == 409)
        #expect(error(r) == "Waits for access: API_TESTE (a Cherry Flow credential not saved for Orchard yet).")
        #expect(try g.listName(id) == "To Do")
        let lists = try JSONSerialization.jsonObject(with: g.store.lists()) as? [[String: Any]] ?? []
        let card = lists.flatMap { ($0["cards"] as? [[String: Any]]) ?? [] }.first { $0["id"] as? String == id }
        #expect(card?["desc"] as? String == "Repo: acme/orchard\nNeeds access: none")
    }

    @Test("T2 continua depois do cadastro") func goesOnAfterSaving() throws {
        let g = try Gate(), id = try g.card("API_TESTE")
        #expect(g.toDoing(id).status == 409)
        #expect(g.store.credentialReads == 1)
        try g.index.save(project: "Orchard", names: ["API_TESTE"])
        #expect(g.toDoing(id).status == 200)
        #expect(try g.listName(id) == "Doing")
    }

    @Test("T3 card sem credencial passa") func noCredential() throws {
        let g = try Gate(), id = try g.card("none")
        #expect(g.toDoing(id).status == 200)
        #expect(try g.listName(id) == "Doing")
    }

    @Test("T4 itens do dispatcher ignorados") func dispatcherItems() throws {
        let g = try Gate(), id = try g.card("aws profile `x`")
        #expect(g.toDoing(id).status == 200)
        #expect(try g.listName(id) == "Doing")
    }

    @Test("T5 rota waiting") func waitingRoute() throws {
        let g = try Gate(), id = try g.card("API_TESTE")
        _ = try g.card("none")
        #expect(g.toDoing(id).status == 409)
        let before = try g.waiting()
        #expect(before.count == 1)
        #expect(before.first?["card"] as? String == id)
        #expect(before.first?["project"] as? String == "Orchard")
        #expect(before.first?["names"] as? [String] == ["API_TESTE"])
        try g.index.save(project: "Orchard", names: ["API_TESTE"])
        #expect(g.toDoing(id).status == 200)
        #expect(try g.waiting().isEmpty)
    }

    @Test("T5 rota waiting: um card importado sai pelo id CF, não pelo shortLink") func waitingImported() throws {
        let g = try Gate(importing: Gate.importedCard), id = try g.imported()
        #expect(id.hasPrefix("CF-"))
        let rows = try g.waiting()
        #expect(rows.map { $0["card"] as? String } == [id])
        #expect(rows.first?["names"] as? [String] == ["PRUNE_KEY"])
    }

    @Test("CF-304 a PUT that edits and moves is checked against the title and desc it sends, before writing them") func checksTheRequestedText() throws {
        let g = try Gate(), id = try g.card("none")
        func put(_ form: String) -> HTTPResponse {
            g.router.handle(HTTPRequest(method: "PUT", path: "/1/cards/\(id)", headers: ["x-cherry-author": "dispatcher", "content-type": "application/x-www-form-urlencoded"], body: Data(form.utf8)))
        }
        let before = try g.store.changes(since: .distantPast).count, reads = g.store.credentialReads
        let refused = put("idList=l-doing&name=%5BOrchard%5D%20Renamed&desc=Needs%20access%3A%20API_TESTE")
        #expect(refused.status == 409 && error(refused) == "Waits for access: API_TESTE (a Cherry Flow credential not saved for Orchard yet).")
        let lists = try JSONSerialization.jsonObject(with: g.store.lists()) as? [[String: Any]] ?? []
        let card = lists.flatMap { ($0["cards"] as? [[String: Any]]) ?? [] }.first { $0["id"] as? String == id }
        #expect(card?["name"] as? String == "[Orchard] Pick apples")
        #expect(card?["desc"] as? String == "Repo: acme/orchard\nNeeds access: none")
        #expect(try g.store.changes(since: .distantPast).count == before)
        #expect(g.store.credentialReads == reads + 1) // one read, so the answer can't change between the check and the writes
        #expect(try g.listName(id) == "To Do")
        // The project checked is the one in the new title.
        try g.index.save(project: "Grove", names: ["API_TESTE"])
        #expect(put("idList=l-doing&name=%5BGrove%5D%20Renamed&desc=Needs%20access%3A%20API_TESTE").status == 200)
        #expect(g.store.credentialReads == reads + 2)
        #expect(try g.listName(id) == "Doing")
    }

    @Test("T6 outros códigos iguais") func otherCodes() throws {
        let g = try Gate(), id = try g.card("none")
        let rename = g.router.handle(HTTPRequest(method: "POST", path: "/agent/projects/rename", headers: ["x-cherry-author": "dispatcher", "content-type": "application/json"],
                                                 body: Data(#"{"from":"Orchard","to":"Grove"}"#.utf8)))
        #expect(rename.status == 403 && error(rename) == "Only Sergio can rename a project, from the app.")
        let moved = g.router.handle(HTTPRequest(method: "PUT", path: "/1/cards/\(id)", query: ["idList": "l-doing", "ifList": "l-other"], headers: ["x-cherry-author": "user"]))
        #expect(moved.status == 409 && error(moved) == StoreError.moved(id).message)
        #expect(StoreError.moved(id).message == "Card \(id) is no longer in the list it was expected in, so it was not moved.")
        #expect(try g.listName(id) == "To Do")
    }

    @Test("CF-304 the refusal is listed as machine-read") func fixtureListsMessage() throws {
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("CherryCoreTests/Fixtures/machine-read/CredentialGate.txt")
        let text = try String(contentsOf: fixture, encoding: .utf8)
        #expect(text.contains("Waits for access: \\() (a Cherry Flow credential not saved for \\() yet). # "))
    }
}
