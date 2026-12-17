import Foundation
import Testing
import CherryCore
@testable import CherryStore

// CF-407: CherryAgent appends the project's free-text rules to every new card of the project. Every sample is invented.

private struct Rules {
    let store: Store, url: URL

    init() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("cf407-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        url = projectRulesURL(home: folder)
        store = try Store(path: ":memory:", projectRules: url)
        let board = #"{"id":"board1","lists":[{"id":"l-todo","name":"To Do","pos":1}],"cards":[]}"#
        _ = try store.importBoard(Data(board.utf8), actions: Data("[]".utf8))
    }

    func save(_ project: String, _ text: String) throws {
        var book = ProjectRulesBook.load(url: url)
        book[project] = ProjectRules(text: text)
        try book.save(url: url)
    }

    /// Creates the card and returns the desc as stored and as answered.
    func create(_ name: String, _ desc: String) throws -> (stored: String, answered: String) {
        let made = try JSONSerialization.jsonObject(with: store.createCard(list: "l-todo", name: name, desc: desc, by: .dispatcher)) as? [String: Any]
        let id = made?["id"] as? String ?? ""
        return (try storedDesc(id), made?["desc"] as? String ?? "")
    }

    func storedDesc(_ id: String) throws -> String {
        let c = try #require(try store.resolve(id))
        return try store.db.query("SELECT desc FROM cards WHERE short = ?", [.text(c.short)]).first?[0].text ?? ""
    }
}

@Suite struct ProjectRulesStoreTests {
    @Test("S5 a new card of the project carries the project rules block") func carriesBlock() throws {
        let r = try Rules()
        try r.save("Acme", "Every commit in Portuguese")
        let desc = try r.create("[Acme] Fix login", "Repo: acme/shop")
        let block = try #require(projectRulesBlock(project: "Acme", rules: ProjectRules(text: "Every commit in Portuguese")))
        #expect(desc.stored == "Repo: acme/shop\n\n## Project rules\n" + block)
        #expect(desc.stored.contains("- Every commit in Portuguese"))
        #expect(desc.answered == desc.stored)
    }

    @Test("a card of another project gets no block") func otherProject() throws {
        let r = try Rules()
        try r.save("Acme", "Every commit in Portuguese")
        #expect(try r.create("[Tiny Blog] Add RSS", "Repo: tiny/blog").stored == "Repo: tiny/blog")
    }

    @Test("a desc that already has the block is left alone") func alreadyHasBlock() throws {
        let r = try Rules()
        try r.save("Acme", "Every commit in Portuguese")
        let desc = "Repo: acme/shop\n\n## Project rules\n<project-rules project=\"Acme\">\n- Older rule\n</project-rules>"
        #expect(try r.create("[Acme] Fix login", desc).stored == desc)
    }

    @Test("rules saved after the agent started apply to the next card") func savedLater() throws {
        let r = try Rules()
        let before = try r.create("[Acme] First", "one")
        try r.save("Acme", "Keep PRs small")
        let after = try r.create("[Acme] Second", "two")
        #expect(before.stored == "one")
        #expect(after.stored.hasPrefix("two\n\n## Project rules\n<project-rules"))
        #expect(after.stored.contains("- Keep PRs small"))
        #expect(try r.storedDesc("CF-1") == "one") // cards already made never change
    }

    @Test("missing or broken project-rules.json changes nothing") func missingOrBroken() throws {
        let r = try Rules()
        let none = try r.create("[Acme] Fix login", "Repo: acme/shop")
        #expect(none.stored == "Repo: acme/shop" && none.answered == "Repo: acme/shop")
        try FileManager.default.createDirectory(at: r.url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: r.url)
        #expect(try r.create("[Acme] Fix login", "Repo: acme/shop").stored == "Repo: acme/shop")
        try Data(#"{"Acme":{"release":true,"text":"  \n "}}"#.utf8).write(to: r.url) // release only, no free text
        #expect(try r.create("[Acme] Fix login", "Repo: acme/shop").stored == "Repo: acme/shop")
        let plain = try Store(path: ":memory:")
        _ = try plain.importBoard(Data(#"{"id":"b","lists":[{"id":"l","name":"To Do","pos":1}],"cards":[]}"#.utf8), actions: Data("[]".utf8))
        let made = try JSONSerialization.jsonObject(with: plain.createCard(list: "l", name: "[Acme] X", desc: "same", by: .dispatcher)) as? [String: Any]
        #expect(made?["desc"] as? String == "same")
    }
}
