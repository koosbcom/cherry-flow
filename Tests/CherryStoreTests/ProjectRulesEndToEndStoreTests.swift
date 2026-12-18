import Foundation
import Testing
import CherryCore
@testable import CherryStore

// CF-415: S5 through CherryAgent. The Rules screen writes the free text, CherryAgent's router creates a card the way the
// dispatcher does, and the card the agent reads carries the rules block; the chat of the same project gets the same lines.
// Temporary folder and in-memory database; no network. Every sample is invented.

@Suite struct ProjectRulesEndToEndStoreTests {
    @Test("S5 free-text rule reaches the card agent and the chat") func freeTextRule() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("cf415-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let url = projectRulesURL(home: home)
        var screen = ProjectRulesScreen(project: "Garden", url: url)
        screen.load()
        screen.text = "Every commit in Portuguese"
        screen.save(now: Date(timeIntervalSince1970: 1_796_731_200))
        #expect(screen.problem == nil)

        let store = try Store(path: ":memory:", projectRules: url)
        let board = #"{"id":"b-cf415","lists":[{"id":"l-todo","name":"To Do","pos":1}],"cards":[]}"#
        _ = try store.importBoard(Data(board.utf8), actions: Data("[]".utf8))
        let router = Router(store: store, dispatcher: { nil })

        func create(_ name: String, _ desc: String) throws -> String {
            let made = router.handle(HTTPRequest(method: "POST", path: "/1/cards", query: ["idList": "l-todo", "name": name, "desc": desc],
                                                 headers: ["x-cherry-author": "dispatcher"]))
            #expect(made.status == 200)
            let answered = try #require(try JSONSerialization.jsonObject(with: made.body) as? [String: Any])
            let id = try #require(answered["id"] as? String)
            // The card as the dispatcher reads it for the card agent: the board's lists with every card's text.
            let read = router.handle(HTTPRequest(method: "GET", path: "/1/boards/b-cf415/lists"))
            #expect(read.status == 200)
            let lists = try #require(try JSONSerialization.jsonObject(with: read.body) as? [[String: Any]])
            let cards = lists.flatMap { $0["cards"] as? [[String: Any]] ?? [] }
            let desc = try #require(cards.first { $0["id"] as? String == id }?["desc"] as? String)
            #expect(answered["desc"] as? String == desc)
            return desc
        }

        let block = try #require(projectRulesBlock(project: "Garden", rules: ProjectRulesBook.load(url: url)["Garden"]))
        let desc = try create("[Garden] Seed packets", "Repo: acme/garden-app\n\n## Goal\nSell seed packets")
        #expect(desc == "Repo: acme/garden-app\n\n## Goal\nSell seed packets" + projectRulesHeading + block)
        #expect(desc.contains("- Every commit in Portuguese"))
        // Another project's card gets no block.
        #expect(try create("[Tiny Blog] Add RSS", "Repo: tiny/blog") == "Repo: tiny/blog")

        // The chat of the same project carries the same line and says to quote it.
        let material = ChatMaterial(project: "Garden", cards: [], claude: URL(fileURLWithPath: "/usr/bin/true"), support: home, projectRules: block)
        let chat = chatPrompt(material: material, context: ChatScreenContext(screen: "Board", project: "Garden"),
                              filesFolder: home.appendingPathComponent("files"), question: "What are the project's rules?")
        #expect(chat.contains("- Every commit in Portuguese"))
        #expect(chat.contains("When asked what the project's rules are, quote these lines."))
    }
}
