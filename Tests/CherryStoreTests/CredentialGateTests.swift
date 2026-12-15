import Foundation
import Testing
import CherryCore
@testable import CherryStore

// CF-304: CherryAgent keeps in To Do a card that asks for a credential name the project has not saved yet. Every sample is invented.

private struct Gate {
    let store: Store, router: Router, index: CredentialIndex, folder: URL

    init() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("cf304-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = credentialIndexURL(home: folder)
        index = CredentialIndex(url: url)
        store = try Store(path: ":memory:", credentialIndex: url)
        let board = #"{"id":"board1","lists":[{"id":"l-todo","name":"To Do","pos":1},{"id":"l-doing","name":"Doing","pos":2}],"cards":[]}"#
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

    @Test("T2 continua depois do cadastro") func goesOnAfterSaving() throws {
        let g = try Gate(), id = try g.card("API_TESTE")
        #expect(g.toDoing(id).status == 409)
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
