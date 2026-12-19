import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
import CherryCore
@testable import CherryStore

// CF-475: S3 and S4 through CherryAgent. The Rules… screen writes the rules file, the app's own requests (`CherryWriter`)
// reach CherryAgent's router, and the store decides where cards land and whether they may go to Done. `gh` is a fake; the
// store is in memory with its files in a temporary folder and a fixed clock. Every repo and card is invented.

private let noon = Date(timeIntervalSince1970: 1_796_731_200)
private func ago(_ minutes: Double) -> Date { noon.addingTimeInterval(-minutes * 60) }
private let app = "acme/garden-app", api = "acme/garden-api", web = "acme/garden-web"

private final class Clock: @unchecked Sendable { var now = noon }

/// Answers `gh pr view <n> --repo <repo> --json headRefOid,statusCheckRollup` with what each PR holds now.
private final class FakeRunner: CommandRunner, @unchecked Sendable {
    var heads: [String: (head: String, lint: String)] = [:]
    private(set) var commands: [[String]] = []
    func run(_ args: [String], in dir: URL) -> CommandResult {
        commands.append(args)
        guard args.starts(with: ["gh", "pr", "view"]), args.count > 5, let pr = heads["\(args[5])#\(args[3])"] else {
            return CommandResult(status: 1, out: "", err: "no answer")
        }
        let out = #"{"headRefOid":"\#(pr.head)","statusCheckRollup":[{"__typename":"CheckRun","name":"lint","status":"COMPLETED","conclusion":"\#(pr.lint)"}]}"#
        return CommandResult(status: 0, out: out, err: "")
    }
}

/// A store in a temporary folder with To Do, Verifying and Done, the rules the screen saved, and the router in front of it.
private struct Agent {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("cf475-\(UUID().uuidString)")
    let clock = Clock()
    let store: Store
    let router: Router
    var rulesURL: URL { projectRulesURL(home: folder) }
    var bookURL: URL { lintBookURL(home: folder) }

    init(refactor: Bool = false, lint: Bool = false, book: LintBook = LintBook()) throws {
        var screen = ProjectRulesScreen(project: "Garden", url: projectRulesURL(home: folder))
        screen.load()
        screen.refactor = refactor
        screen.lint = lint
        screen.save(now: ago(60))
        try #require(screen.problem == nil)
        try book.save(url: lintBookURL(home: folder))
        let clock = self.clock
        store = try Store(path: ":memory:", now: { clock.now }, projectRules: projectRulesURL(home: folder), lintBook: lintBookURL(home: folder))
        let board = #"{"id":"b-cf475","lists":[{"id":"l-todo","name":"To Do","pos":1},{"id":"l-verifying","name":"Verifying","pos":2},{"id":"l-done","name":"Done","pos":3}],"cards":[]}"#
        _ = try store.importBoard(Data(board.utf8), actions: Data("[]".utf8))
        router = Router(store: store, dispatcher: { nil })
    }

    func remove() { try? FileManager.default.removeItem(at: folder) }

    /// Sends the app's request to the router, as `Web.load` would over the socket. Returns the new card's id.
    func send(_ r: URLRequest) throws -> String {
        let headers = (r.allHTTPHeaderFields ?? [:]).reduce(into: [String: String]()) { $0[$1.key.lowercased()] = $1.value }
        let answer = router.handle(HTTPRequest(method: r.httpMethod ?? "GET", path: r.url?.path ?? "", headers: headers, body: r.httpBody ?? Data()))
        try #require(answer.status == 200, "\(String(decoding: answer.body, as: UTF8.self))")
        let made = try #require(try JSONSerialization.jsonObject(with: answer.body) as? [String: Any])
        return try #require(made["id"] as? String)
    }

    func row(_ id: String) throws -> (list: String, desc: String) {
        let c = try #require(try store.resolve(id))
        let r = try #require(try store.db.query("SELECT list, desc FROM cards WHERE short = ?", [.text(c.short)]).first)
        return (r[0].text ?? "", r[1].text ?? "")
    }

    /// A card the dispatcher makes in Verifying, `minutes` after the rule was turned on.
    func card(_ title: String, repo: String, minutes: Double = 10) throws -> String {
        clock.now = ago(60).addingTimeInterval(minutes * 60)
        let made = try JSONSerialization.jsonObject(with: store.createCard(list: "l-verifying", name: title, desc: "Repo: \(repo)", by: .dispatcher)) as? [String: Any]
        return try #require(made?["id"] as? String)
    }

    func comment(_ id: String, _ text: String) throws {
        clock.now = clock.now.addingTimeInterval(60)
        try store.comment(id, text, by: .dispatcher)
    }

    func comments(_ id: String) throws -> [TrelloComment] { try decodeComments(store.comments(id)) }

    /// Nil when the card reached Done; the refusal otherwise, with the card still in Verifying.
    func done(_ id: String) throws -> String? {
        do { try store.move(id, toList: "l-done", by: .dispatcher) } catch StoreError.notAllowed(let why) {
            #expect(try row(id).list == "l-verifying")
            return why
        }
        #expect(try row(id).list == "l-done")
        return nil
    }
}

@Suite struct DefaultRulesEndToEndStoreTests {
    @Test("S3 the refactor card the app asks for lands in To Do with its Refactor of line and only the delivery's files")
    func refactorCardInToDo() throws {
        let agent = try Agent(refactor: true)
        defer { agent.remove() }
        let files = ["Sources/Beds/BedsAPI.swift", "Sources/Beds/Bed.swift", "Sources/Beds/BedsView.swift"]
        let desc = refactorCardDesc(project: "Garden", repo: app, deliverable: "D1", files: files)
        let id = try agent.send(CherryWriter().createTask(list: .toDo, title: refactorCardTitle(project: "Garden", feature: "Beds", repo: app),
                                                          desc: desc, agent: refactorAgentName))

        let made = try agent.row(id)
        #expect(made.list == "l-todo")
        // The rule has no free text and lint is off: the card is the app's desc as sent.
        #expect(made.desc == desc)
        #expect(refactorOfLine(made.desc) == "D1")
        #expect(made.desc.contains("Path: \(files.joined(separator: ", "))\n"))
        let changes = try agent.store.changes(since: ago(120))
        #expect(changes.last?.author == "agent:\(refactorAgentName)")

        // The refactor card is a standalone card: with no lint rule it reaches Done like any other.
        try agent.store.move(id, toList: "l-verifying", by: .dispatcher)
        #expect(try agent.done(id) == nil)
    }

    @Test("S4 lint setup cards land in To Do once, a red lint line keeps a card out of Done until a green one on a new head, a local linter needs the local line")
    func lintGateThroughTheAgent() throws {
        var book = LintBook()
        book[repo: app] = LintBook.Entry(lint: .missing, readAt: ago(50))
        book[repo: api] = LintBook.Entry(lint: .configured(command: "swiftlint --strict", check: "lint"), readAt: ago(50))
        book[repo: web] = LintBook.Entry(lint: .configured(command: "swiftlint", check: nil), readAt: ago(50))
        let agent = try Agent(lint: true, book: book)
        defer { agent.remove() }
        let rules = ProjectRulesBook.load(url: agent.rulesURL)
        let repos = [api, app, web]

        // The setup cards: A sets lint up, C puts its linter in CI. Both land in To Do with their `Lint setup:` line.
        let jobs = dueLintSetups(project: "Garden", repos: repos, book: LintBook.load(url: agent.bookURL), boardDescs: [], rules: rules["Garden"])
        #expect(jobs.map(\.repo) == [app, web])
        #expect(jobs.map(\.kind) == [.setup, .ci])
        var setupIDs: [String] = []
        for job in jobs {
            let id = try agent.send(CherryWriter().createTask(list: .toDo, title: lintSetupCardTitle(job: job), desc: lintSetupCardDesc(job: job),
                                                              agent: lintSetupAgentName))
            let made = try agent.row(id)
            #expect(made.list == "l-todo")
            #expect(lintSetupRepo(made.desc) == job.repo)
            setupIDs.append(id)
        }
        // The board now holds them: the next refresh makes none.
        let descs = try setupIDs.map { try agent.row($0).desc }
        #expect(dueLintSetups(project: "Garden", repos: repos, book: LintBook.load(url: agent.bookURL), boardDescs: descs, rules: rules["Garden"]).isEmpty)

        // B's new card: its lint check fails on the first head. The app writes the red line; Done is refused.
        let gh = FakeRunner()
        let b = try agent.card("[Garden] Beds api", repo: api)
        let lintB = try #require(book[repo: api]?.lint)
        gh.heads["\(api)#21"] = ("1111111", "FAILURE")
        let read1 = try #require(readLintVerdict(repo: api, pr: 21, lint: lintB, runner: gh))
        let red = try #require(lintLineToWrite(comments: try agent.comments(b), repo: api, head: read1.head, verdict: read1.verdict))
        #expect(red == "Lint: \(api): red @1111111: check lint is FAILURE")
        try agent.comment(b, red)
        let refused = try #require(try agent.done(b))
        #expect(refused.contains("is red @1111111"))
        #expect(try agent.comments(b).contains { $0.text == refused })
        // Nothing new on the PR: no second line.
        let again = try #require(readLintVerdict(repo: api, pr: 21, lint: lintB, runner: gh))
        #expect(lintLineToWrite(comments: try agent.comments(b), repo: api, head: again.head, verdict: again.verdict) == nil)

        // A push: the new head is green. The app writes the green line; Done is accepted.
        gh.heads["\(api)#21"] = ("2222222", "SUCCESS")
        let read2 = try #require(readLintVerdict(repo: api, pr: 21, lint: lintB, runner: gh))
        let green = try #require(lintLineToWrite(comments: try agent.comments(b), repo: api, head: read2.head, verdict: read2.verdict))
        #expect(green == "Lint: \(api): green @2222222")
        try agent.comment(b, green)
        #expect(try agent.done(b) == nil)

        // C's lint has no CI check: refused until the builder's local green line, then accepted.
        let c = try agent.card("[Garden] Beds page", repo: web)
        #expect(try agent.done(c)?.contains("(local: swiftlint)") == true)
        try agent.comment(c, lintLine(repo: web, head: "3333333", verdict: .green, local: "swiftlint"))
        #expect(try agent.done(c) == nil)

        // A repo without lint never blocks, and neither does a setup card.
        let a = try agent.card("[Garden] Beds screen", repo: app)
        #expect(try agent.done(a) == nil)
        try agent.store.move(setupIDs[1], toList: "l-verifying", by: .dispatcher)
        #expect(try agent.done(setupIDs[1]) == nil)
    }
}
