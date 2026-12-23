import Foundation
import Testing
import CherryCore
@testable import CherryStore

// CF-473: with the project's lint rule on, CherryAgent moves a card of a linted repo to Done only when the repo's latest
// `Lint:` line on the card is green. Every sample is invented.

private final class Clock: @unchecked Sendable { var now = Date(timeIntervalSince1970: 1_796_731_200) }

private struct Gate {
    let store: Store, rulesURL: URL, bookURL: URL, clock = Clock()
    var lintSince: Date { Date(timeIntervalSince1970: 1_796_731_200) }

    init(lint: RepoLint?, rule: Bool = true) throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("cf473-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        rulesURL = projectRulesURL(home: folder)
        bookURL = lintBookURL(home: folder)
        let clock = self.clock
        store = try Store(path: ":memory:", now: { clock.now }, projectRules: rulesURL, lintBook: bookURL)
        let board = #"{"id":"board1","lists":[{"id":"l-todo","name":"To Do","pos":1},{"id":"l-verifying","name":"Verifying","pos":2},{"id":"l-done","name":"Done","pos":3}],"cards":[]}"#
        _ = try store.importBoard(Data(board.utf8), actions: Data("[]".utf8))
        var rules = ProjectRulesBook()
        rules["Acme"] = rule ? ProjectRules(lint: true, lintSince: lintSince) : ProjectRules(text: "Keep PRs small")
        try rules.save(url: rulesURL)
        var book = LintBook()
        if let lint { book[repo: "o/r"] = LintBook.Entry(lint: lint, readAt: lintSince) }
        try book.save(url: bookURL)
    }

    /// A card made `minutes` after lintSince (negative: before), in Verifying.
    func card(_ desc: String = "Repo: o/r", minutes: Double = 10) throws -> String {
        clock.now = lintSince.addingTimeInterval(minutes * 60)
        let made = try JSONSerialization.jsonObject(with: store.createCard(list: "l-verifying", name: "[Acme] Fix login", desc: desc, by: .dispatcher)) as? [String: Any]
        return made?["id"] as? String ?? ""
    }

    func say(_ id: String, _ texts: String...) throws {
        for text in texts {
            clock.now = clock.now.addingTimeInterval(60)
            try store.comment(id, text, by: .dispatcher)
        }
    }

    func list(_ id: String) throws -> String? {
        let c = try #require(try store.resolve(id))
        return try store.db.query("SELECT list FROM cards WHERE short = ?", [.text(c.short)]).first?[0].text
    }

    func commentTexts(_ id: String) throws -> [String] {
        let rows = try JSONSerialization.jsonObject(with: store.comments(id)) as? [[String: Any]] ?? []
        return rows.compactMap { ($0["data"] as? [String: Any])?["text"] as? String }
    }

    /// The move's refusal reason, or nil when the card reached Done.
    func done(_ id: String) throws -> String? {
        do { try store.move(id, toList: "l-done", by: .dispatcher) } catch StoreError.notAllowed(let why) {
            #expect(try list(id) == "l-verifying")
            return why
        }
        #expect(try list(id) == "l-done")
        return nil
    }
}

@Suite struct LintGateStoreTests {
    private let ci = RepoLint.configured(command: "swiftlint", check: "lint")

    @Test("S4 CI check and no Lint line: Done refused with the reason, commented on the card") func noLine() throws {
        let g = try Gate(lint: ci)
        let id = try g.card()
        let why = try #require(try g.done(id))
        #expect(why.contains("o/r"))
        #expect(try g.commentTexts(id).first == why)
        // A second refusal with the same reason doesn't comment again.
        _ = try g.done(id)
        #expect(try g.commentTexts(id).filter { $0 == why }.count == 1)
    }

    @Test("S4 CI check and a green line: Done accepted") func green() throws {
        let g = try Gate(lint: ci)
        let id = try g.card()
        try g.say(id, "Lint: o/r: green @a1")
        #expect(try g.done(id) == nil)
    }

    @Test("S4 CI check, green then waiting on a new head: refused") func newHead() throws {
        let g = try Gate(lint: ci)
        let id = try g.card()
        try g.say(id, "Lint: o/r: green @a1", "Lint: o/r: waiting @b2: lint did not run on this head")
        #expect(try g.done(id) != nil)
    }

    @Test("S4 CI check and only a local line: refused") func localOnCI() throws {
        let g = try Gate(lint: ci)
        let id = try g.card()
        try g.say(id, "Lint: o/r: green @a1 (local: swiftlint)")
        #expect(try g.done(id) != nil)
    }

    @Test("S4 no CI check: a local green line is enough, none is refused") func localOnly() throws {
        let g = try Gate(lint: .configured(command: "swiftlint", check: nil))
        let ok = try g.card()
        try g.say(ok, "Lint: o/r: green @a1 (local: swiftlint)")
        #expect(try g.done(ok) == nil)
        let bare = try g.card()
        #expect(try g.done(bare) != nil)
    }

    @Test("S4 the updateCard route is gated too") func updateRoute() throws {
        let g = try Gate(lint: ci)
        let id = try g.card()
        #expect(throws: StoreError.self) { try g.store.updateCard(id, name: "[Acme] Renamed", desc: nil, toList: "l-done", by: .dispatcher) }
        #expect(try g.list(id) == "l-verifying")
        try g.say(id, "Lint: o/r: green @a1")
        try g.store.updateCard(id, name: nil, desc: nil, toList: "l-done", by: .dispatcher)
        #expect(try g.list(id) == "l-done")
    }

    @Test("S4 old card, repo missing, Lint setup card or rule off: accepted") func passes() throws {
        let g = try Gate(lint: ci)
        #expect(try g.done(try g.card(minutes: -10)) == nil)
        #expect(try g.done(try g.card("Repo: o/r\nLint setup: o/r")) == nil)
        #expect(try g.done(try g.card("Repo: x/y")) == nil)
        let missing = try Gate(lint: .missing)
        #expect(try missing.done(try missing.card()) == nil)
        let off = try Gate(lint: ci, rule: false)
        #expect(try off.done(try off.card()) == nil)
    }

    @Test("A stage card has no PR to read lint from: approving it reaches Done", arguments: ["local", "dev", "prod"]) func stageCard(_ stage: String) throws {
        let g = try Gate(lint: ci)
        let id = try g.card("Topic: Saved cart\nStage: \(stage)\nRepo: o/r")
        try g.say(id, "Lint: o/r: green @a1 (local: swiftlint)")
        #expect(try g.done(id) == nil)
        // The words in a card's body, or the promote card that opens the PR, don't open the gate.
        #expect(try g.done(try g.card("Repo: o/r\n\n## Goal\nStage: local")) != nil)
        #expect(try g.done(try g.card("Repo: o/r\nPromote: feature/saved-cart")) != nil)
    }

    @Test("S4 a new card carries the lint line only with the rule on") func blockOnCard() throws {
        let g = try Gate(lint: ci)
        let on = try g.store.db.query("SELECT desc FROM cards WHERE short = ?", [.text(try g.card())]).first?[0].text ?? ""
        #expect(on.contains("Run the repo's lint before you finish."))
        let off = try Gate(lint: ci, rule: false)
        let desc = try off.store.db.query("SELECT desc FROM cards WHERE short = ?", [.text(try off.card())]).first?[0].text ?? ""
        #expect(desc.contains("Keep PRs small") && !desc.contains("Run the repo's lint"))
    }
}
