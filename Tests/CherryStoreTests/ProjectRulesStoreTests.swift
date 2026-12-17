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
        let board = #"{"id":"board1","lists":[{"id":"l-todo","name":"To Do","pos":1},{"id":"l-backlog","name":"Backlog","pos":2}],"cards":[]}"#
        _ = try store.importBoard(Data(board.utf8), actions: Data("[]".utf8))
    }

    func save(_ project: String, _ text: String) throws {
        var book = ProjectRulesBook.load(url: url)
        book[project] = ProjectRules(text: text)
        try book.save(url: url)
    }

    /// Creates the card and returns the desc as stored and as answered.
    func create(_ name: String, _ desc: String, list: String = "l-todo") throws -> (stored: String, answered: String) {
        let made = try JSONSerialization.jsonObject(with: store.createCard(list: list, name: name, desc: desc, by: .dispatcher)) as? [String: Any]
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

    @Test("F1 the project in the title matches the rules whatever its case") func anyCase() throws {
        let r = try Rules()
        try r.save("Plum", "Keep PRs small")
        let desc = try r.create("[plum] Fix login", "Repo: plum/app").stored
        #expect(desc.contains("<project-rules project=\"Plum\">"))
        #expect(desc.contains("- Keep PRs small"))
    }

    @Test("F2 the rules block does not count toward the 8,000 characters of a To Do card") func blockOutsideLimit() throws {
        let r = try Rules()
        try r.save("Acme", String(repeating: "Write every commit subject in Portuguese\n", count: 8))
        let head = "Repo: acme/shop\nDepends on: none\n\n## Acceptance criteria\n- [ ] works\n"
        let own = head + String(repeating: "x", count: 7_900 - head.utf16.count)
        let stored = try r.create("[Acme] Fix login", own).stored
        #expect(stored.utf16.count > 8_000)
        #expect(toDoProblems(title: "[Acme] Fix login", desc: stored) { _ in true } == nil)
        let over = own + String(repeating: "y", count: 101)
        #expect(toDoProblems(title: "[Acme] Fix login", desc: try r.create("[Acme] Too long", over).stored) { _ in true }?.contains("8,000") == true)
    }

    @Test("F3 a rule with a NUL character reaches the database whole") func nulCharacter() throws {
        let r = try Rules()
        try FileManager.default.createDirectory(at: r.url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"Acme":{"release":false,"text":"Keep\u0000 PRs small\nTest first"}}"#.utf8).write(to: r.url)
        let desc = try r.create("[Acme] Fix login", "Repo: acme/shop")
        #expect(desc.stored == desc.answered)
        #expect(desc.stored.hasSuffix("- Test first\n</project-rules>"))
        #expect(desc.stored.contains("- Keep PRs small"))
    }

    @Test("F2 an edit that keeps the block and adds text after it counts only the card's own text") func textAfterBlock() throws {
        let r = try Rules()
        try r.save("Acme", String(repeating: "Write every commit subject in Portuguese\n", count: 8))
        let head = "Repo: acme/shop\nDepends on: none\n\n## Acceptance criteria\n- [ ] works\n"
        let stored = try r.create("[Acme] Fix login", head + String(repeating: "x", count: 7_900 - head.utf16.count)).stored
        #expect(toDoProblems(title: "[Acme] Fix login", desc: stored + "\n") { _ in true } == nil)
        #expect(toDoProblems(title: "[Acme] Fix login", desc: stored + "\nNote") { _ in true } == nil)
        #expect(toDoProblems(title: "[Acme] Fix login", desc: stored + String(repeating: "z", count: 101)) { _ in true }?.contains("8,000") == true)
    }

    @Test("F4 a new card's text counts whole, a block written by its author included") func newCardCountsWhole() throws {
        let r = try Rules()
        let head = "Repo: acme/shop\nDepends on: none\n\n## Acceptance criteria\n- [ ] works\n"
        let own = head + String(repeating: "x", count: 7_900 - head.utf16.count)
        let written = own + "\n\n## Project rules\n" + projectRulesBlock(project: "Acme", rules: ProjectRules(text: String(repeating: "Written by hand\n", count: 20)))!
        #expect(written.utf16.count > 8_000)
        #expect(toDoProblems(title: "[Acme] Fix login", desc: written, new: true) { _ in true }?.contains("8,000") == true)
        #expect(throws: StoreError.self) { try r.store.createTask(.toDo, title: "[Acme] Fix login", desc: written, agent: "planner") }
        #expect(toDoProblems(title: "[Acme] Fix login", desc: own, new: true) { _ in true } == nil)
    }

    @Test("F5 an exact project key wins over one that differs only in case") func exactKeyFirst() throws {
        let r = try Rules()
        try r.save("PLUM", "Shouted rule")
        try r.save("Plum", "Quiet rule")
        let desc = try r.create("[Plum] Fix login", "Repo: plum/app").stored
        #expect(desc.contains("- Quiet rule") && !desc.contains("Shouted rule"))
    }

    @Test("F6 a NUL inside a closing tag is dropped before the tag is neutralized") func nulInTag() throws {
        let r = try Rules()
        try FileManager.default.createDirectory(at: r.url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"Acme":{"release":false,"text":"Keep </project\u0000-rules> out"}}"#.utf8).write(to: r.url)
        let desc = try r.create("[Acme] Fix login", "Repo: acme/shop").stored
        #expect(desc.ranges(of: "</project-rules>").count == 1)
        #expect(desc.contains("- Keep &lt;/project-rules> out"))
    }

    @Test("F2 an edit of a near-limit card that keeps the rules block fits the 16,384 characters") func editNearLimit() throws {
        let r = try Rules()
        try r.save("Acme", String(repeating: "Write every commit subject in Portuguese\n", count: 8))
        let stored = try r.create("[Acme] Big notes", String(repeating: "x", count: 16_200), list: "l-backlog").stored
        #expect(stored.utf16.count > 16_384)
        let card = CardSnapshot(card: "CF-1", title: "[Acme] Big notes", desc: stored, list: .backlog)
        func edit(_ after: String) -> Result<CheckedProposal, ChatRefusal> {
            validate(ChatProposal(id: "p1", kind: .editText, card: "CF-1", before: stored, after: after, why: "Tidy."), project: "Acme", cards: [card])
        }
        guard case .success = edit(stored + "\nMore") else { Issue.record("The edit that keeps the block should pass"); return }
        let block = String(stored[stored.range(of: projectRulesHeading)!.lowerBound...])
        guard case .failure(let refusal) = edit(String(repeating: "x", count: 16_385) + block) else { Issue.record("16,385 characters of its own text should be refused"); return }
        #expect(refusal.reason.contains("16,384"))
    }

    @Test("F7 a renamed project takes the rules of its shown name before its old name") func renamedShownFirst() throws {
        let r = try Rules()
        try r.save("Mint", "Old name rule")
        try r.save("plum", "New name rule")
        _ = try r.create("[Mint] Seed", "first")
        _ = try r.store.renameProject("Mint", to: "Plum", by: .user, businesses: ["mint"]) // the dispatcher's: titles keep Mint
        #expect(try r.store.shownNames() == ["Mint": "Plum"])
        let desc = try r.create("[Plum] Fix login", "Repo: mint/app").stored
        #expect(desc.contains("- New name rule") && !desc.contains("Old name rule"))
    }
}
