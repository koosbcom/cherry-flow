import Foundation
import Testing
import CherryCore
@testable import CherryStore

// CF-470: the refactor card the app asks CherryAgent for lands in To Do, where the dispatcher takes it, with the project's
// rules block appended. Every sample is invented.

@Suite struct RefactorCardStoreTests {
    @Test("S3 the refactor card is created in To Do with the project rules block and reads as a refactor card") func created() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("cf470-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let rulesURL = projectRulesURL(home: folder)
        var book = ProjectRulesBook()
        book["Garden"] = ProjectRules(refactor: true, text: "Keep PRs small")
        try book.save(url: rulesURL)
        let store = try Store(path: ":memory:", projectRules: rulesURL)
        let board = #"{"id":"board1","lists":[{"id":"l-todo","name":"To Do","pos":1},{"id":"l-backlog","name":"Backlog","pos":2}],"cards":[]}"#
        _ = try store.importBoard(Data(board.utf8), actions: Data("[]".utf8))

        let desc = refactorCardDesc(project: "Garden", repo: "acme/garden-app", deliverable: "D1", files: ["Sources/A.swift", "Sources/B.swift"], feature: "Alerts")
        let id = try store.createTask(.toDo, title: refactorCardTitle(project: "Garden", feature: "Alerts", repo: "acme/garden-app"), desc: desc, agent: refactorAgentName)

        let c = try #require(try store.resolve(id))
        let row = try #require(try store.db.query("SELECT list, desc FROM cards WHERE short = ?", [.text(c.short)]).first)
        #expect(row[0].text == "l-todo")
        let stored = row[1].text ?? ""
        let block = try #require(projectRulesBlock(project: "Garden", rules: ProjectRules(text: "Keep PRs small")))
        #expect(stored == desc + "\n\n## Project rules\n" + block)
        #expect(isRefactorCard(desc: stored))
        #expect(refactorOfLine(stored) == "D1")
    }
}
