import Foundation
import Testing
@testable import CherryCore

// CF-415: every scenario of the project rules delivery, end to end through the real pieces: the rules file written by the
// Rules screen, the hover card and its timer, the board snapshot, the release jobs and the publisher, the comment lines,
// the Deliverables rows and the prompts. `gh` and the agent are fakes; no network, no Keychain. Every sample is invented.

private let app = "acme/garden-app", api = "acme/garden-api"
private let start = "0000000000000000000000000000000000000a01"
private let featSha = "b2c3d4e5f60718293a4b5c6d7e8f901234567890"
private let appMerge = "2222222222222222222222222222222222222222"
private let apiMerge = "1111111111111111111111111111111111111111"
private let appPR = URL(string: "https://github.com/\(app)/pull/42")!
private let apiPR = URL(string: "https://github.com/\(api)/pull/7")!

private func ok(_ out: String = "") -> CommandResult { CommandResult(status: 0, out: out, err: "") }
private func fail(_ err: String) -> CommandResult { CommandResult(status: 1, out: "", err: err) }

/// A temporary home with its own rules file and release locks, removed at the end of the test.
private struct Home {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("cf415-\(UUID().uuidString)")
    var rules: URL { projectRulesURL(home: root) }
    var locks: URL { root.appendingPathComponent("release-locks") }
    func remove() { try? FileManager.default.removeItem(at: root) }

    /// Turns release on (and sets the free text) through the Rules screen, as the owner does.
    func saveRules(_ project: String, release: Bool, text: String = "", at: Date) {
        var screen = ProjectRulesScreen(project: project, url: rules)
        screen.load()
        screen.release = release
        screen.text = text
        screen.save(now: at)
    }
}

/// GitHub for a few repos, each with a straight history whose first commit was released as v1.2.0.
private final class FakeGitHub: CommandRunner, @unchecked Sendable {
    struct Repo {
        var history: [(sha: String, message: String)]
        var tags: [(name: String, sha: String)] = [("v1.2.0", start)]
        var releases = ["v1.2.0"]
    }
    var repos: [String: Repo] = [:]
    var prs: [URL: (sha: String, at: Date)] = [:]
    /// Repos whose `gh release create` is refused.
    var refuse: Set<String> = []
    private(set) var commands: [[String]] = []
    private let lock = NSLock()

    func run(_ args: [String], in dir: URL) -> CommandResult { lock.withLock { answer(args) } }
    var creates: [[String]] { lock.withLock { commands.filter { $0.starts(with: ["gh", "release", "create"]) } } }

    private func answer(_ args: [String]) -> CommandResult {
        commands.append(args)
        guard args.first == "gh" else { return fail("not gh: \(args.joined(separator: " "))") }
        if args.starts(with: ["gh", "pr", "view"]) {
            guard let pr = prs[URL(string: args[3])!] else { return fail("no such PR") }
            let at = ISO8601DateFormatter().string(from: pr.at)
            return ok(#"{"state":"MERGED","mergeCommit":{"oid":"\#(pr.sha)"},"mergedAt":"\#(at)"}"#)
        }
        if args.starts(with: ["gh", "release"]), let i = args.firstIndex(of: "--repo"), let repo = repos[args[i + 1]] {
            let name = args[i + 1], tag = args[3]
            if args[2] == "create" {
                if refuse.contains(name) { return fail("HTTP 403: Resource not accessible by integration") }
                // The card asks for a published release: a draft is refused here, so a test that expects a release fails.
                if args.contains("--draft") { return fail("draft releases are not what the release rule publishes") }
                let target = args[args.firstIndex(of: "--target")! + 1]
                repos[name]!.tags.append((tag, target)); repos[name]!.releases.append(tag)
                return ok()
            }
            guard repo.releases.contains(tag) else { return fail("release not found") }
            return ok(#"{"url":"https://github.com/\#(name)/releases/tag/\#(tag)"}"#)
        }
        guard args.count > 2, args[1] == "api" else { return fail("unexpected: \(args.joined(separator: " "))") }
        let path = args[2].split(separator: "/").map(String.init)
        guard path.count >= 4, let repo = repos["\(path[1])/\(path[2])"] else { return fail("unexpected: \(args[2])") }
        switch path[3] {
        case "tags": return ok(repo.tags.map { "\($0.name) \($0.sha)\n" }.joined())
        case "releases": return repo.releases.last.map { ok(#"{"tag_name":"\#($0)"}"#) } ?? fail("gh: Not Found (HTTP 404)")
        case "compare":
            let refs = path[4].split(separator: "?")[0].components(separatedBy: "...")
            let base = repo.tags.first { $0.name == refs[0] }?.sha ?? refs[0]
            guard let b = repo.history.firstIndex(where: { $0.sha == base }),
                  let h = repo.history.firstIndex(where: { $0.sha == refs[1] }) else { return fail("no such ref") }
            let items = (h > b ? Array(repo.history[(b + 1)...h]) : []).map { #"{"sha":"\#($0.sha)","commit":{"message":"\#($0.message)"}}"# }
            return ok(#"[{"commits":[\#(items.joined(separator: ","))]}]"#)
        default: return fail("unexpected: \(args[2])")
        }
    }
}

/// The agent: minor for whatever it is shown, citing the first commit of the prompt's list.
private final class FakeAgent: @unchecked Sendable {
    let why: String
    private(set) var prompts: [String] = []
    private let lock = NSLock()
    init(why: String) { self.why = why }
    var ask: @Sendable (String) async throws -> String {
        { [self] prompt in
            lock.withLock { prompts.append(prompt) }
            let cited = prompt.split(separator: "\n").first { $0.hasPrefix("- ") }.map { String($0.dropFirst(2).prefix(7)) } ?? ""
            return #"{"level":"minor","why":"\#(why)","commits":["\#(cited)"]}"#
        }
    }
    var count: Int { lock.withLock { prompts.count } }
}

/// Trello in memory. Comments arrive as the app's `TrelloWriter` builds them and are read back with `TrelloReader` and
/// `decodeComments`, so a line reaches a card only through the request the app sends.
private final class FakeTrello: @unchecked Sendable {
    private var stored: [String: [(at: Date, text: String)]] = [:]
    private var clock = noon
    let writer = TrelloWriter(key: "k-invented", token: "t-invented")
    let reader = TrelloReader(boardID: "b-invented", key: "k-invented", token: "t-invented")

    /// A comment someone else wrote (the dispatcher's `Merged:` lines).
    func seed(_ card: String, _ text: String, at: Date) { stored[card, default: []].append((at, text)) }

    /// Takes a comment request: POST `/1/cards/<card>/actions/comments` with a `text=` form. Returns the HTTP status.
    func send(_ r: URLRequest) -> Int {
        let parts = r.url?.path.split(separator: "/").map(String.init) ?? []
        guard r.httpMethod == "POST", parts.count == 5, parts[0] == "1", parts[1] == "cards", parts[3...] == ["actions", "comments"],
              let body = r.httpBody.map({ String(decoding: $0, as: UTF8.self) }), body.hasPrefix("text="),
              let text = String(body.dropFirst(5)).removingPercentEncoding else { return 400 }
        clock = clock.addingTimeInterval(1)
        stored[parts[2], default: []].append((clock, text))
        return 200
    }

    /// Answers a comments read: GET `/1/cards/<card>/actions` with `filter=commentCard`, Trello's shape, newest first.
    func answer(_ r: URLRequest) -> Data {
        let parts = r.url?.path.split(separator: "/").map(String.init) ?? []
        let query = URLComponents(url: r.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
        guard r.httpMethod == "GET", parts.count == 4, parts[3] == "actions",
              query.contains(URLQueryItem(name: "filter", value: "commentCard")) else { return Data("[]".utf8) }
        let items: [[String: Any]] = (stored[parts[2]] ?? []).reversed().enumerated().map { i, c in
            ["id": "a\(i)", "date": ISO8601DateFormatter().string(from: c.at), "data": ["text": c.text]]
        }
        return try! JSONSerialization.data(withJSONObject: items)
    }

    /// A card's comments as the app reads them.
    func comments(_ card: String) throws -> [TrelloComment] { try decodeComments(answer(reader.comments(card: card))) }
}

/// One refresh as the app runs it: the rules read from disk, every candidate card's comments read from Trello, the due jobs
/// (standalone and the delivery's), oldest merge first, each line sent as a comment on the job's card. Returns what was sent.
private func refresh(board: BoardSnapshot, deliverables: [Deliverable] = [], home: Home, gh: FakeGitHub, agent: FakeAgent,
                     trello: FakeTrello) async throws -> [(card: String, line: String)] {
    let rules = ProjectRulesBook.load(url: home.rules), tasks = board.releaseCandidates
    var comments: [String: [TrelloComment]] = [:]
    for t in tasks { comments[t.id] = try trello.comments(t.id) }
    let jobs = releaseJobsToRun(tasks: tasks, rules: rules, comments: comments, running: [])
        + deliverables.flatMap { dueDeliveryReleases(deliverable: $0, tasks: tasks, comments: comments, rules: rules) }
    var posted: [(card: String, line: String)] = []
    for job in orderReleaseJobs(jobs, runner: gh).run {
        if let line = await runReleaseJob(job, runner: gh, ask: agent.ask, lockFolder: home.locks) {
            #expect(trello.send(trello.writer.comment(card: job.card, text: line)) == 200)
            posted.append((job.card, line))
        }
    }
    return posted
}

@Suite struct ProjectRulesEndToEndTests {
    @Test("S1 hovering a project shows its rules and Credentials opens that project's credentials") func hover() throws {
        let home = Home()
        defer { home.remove() }
        home.saveRules("Garden", release: true, text: "Every commit in Portuguese\n- Keep PRs small", at: ago(30))
        home.saveRules("Tiny Blog", release: false, text: "Posts in plain English", at: ago(30))

        let book = ProjectRulesBook.load(url: home.rules)
        let card = projectHoverCard(project: "Garden", rules: book["Garden"], canEdit: true, canCredentials: true)
        #expect(card.project == "Garden")
        #expect(card.lines == ["GitHub release on", "Every commit in Portuguese", "Keep PRs small"])
        #expect(card.actions == [.rules, .credentials, .rename, .delete])
        // Each project's card shows its own rules only.
        #expect(projectHoverCard(project: "Tiny Blog", rules: book["Tiny Blog"], canEdit: true, canCredentials: true).lines == ["Posts in plain English"])

        // Credentials on that card opens that project's credentials.
        let chosen = try #require(card.actions.first { $0 == .credentials })
        #expect(projectCardEffect(chosen, project: card.project) == .openCredentials("Garden"))

        // The card stays closed before the delay and opens once it has passed; choosing the action closes it.
        let enter = ago(1)
        var timer = HoverCardTimer()
        timer.handle(.enterRow, at: enter)
        #expect(!timer.isOpen(at: enter))
        #expect(!timer.isOpen(at: enter.addingTimeInterval(HoverCardTimer.openDelay - 0.05)))
        #expect(timer.nextDeadline == enter.addingTimeInterval(HoverCardTimer.openDelay))
        timer.tick(at: enter.addingTimeInterval(HoverCardTimer.openDelay))
        #expect(timer.isOpen(at: enter.addingTimeInterval(HoverCardTimer.openDelay)))
        timer.handle(.leaveRow, at: enter.addingTimeInterval(0.5))
        timer.handle(.enterCard, at: enter.addingTimeInterval(0.6))
        #expect(timer.isOpen(at: noon))
        timer.handle(.actionChosen, at: noon)
        #expect(!timer.isOpen(at: noon))
    }

    @Test("S2 release turned on in Rules survives a restart and shows as on") func releaseSurvivesRestart() throws {
        let home = Home()
        defer { home.remove() }
        var screen = ProjectRulesScreen(project: "Garden", url: home.rules)
        screen.load()
        #expect(!screen.release)
        screen.release = true
        #expect(screen.canSave)
        screen.save(now: ago(45))
        #expect(screen.problem == nil)

        // A restart: another screen reads the file again.
        var again = ProjectRulesScreen(project: "Garden", url: home.rules)
        again.load()
        #expect(again.release)
        #expect(!again.canSave)
        let book = ProjectRulesBook.load(url: home.rules)
        #expect(book["Garden"] == ProjectRules(release: true, releaseSince: ago(45)))
        #expect(projectHoverCard(project: "Garden", rules: book["Garden"], canEdit: true, canCredentials: true).lines == ["GitHub release on"])
    }

    @Test("S3 standalone card merged publishes one release above the previous tag with the why and comments the link")
    func standaloneRelease() async throws {
        let home = Home()
        defer { home.remove() }
        home.saveRules("Garden", release: true, at: ago(60))
        let gh = FakeGitHub()
        gh.repos[app] = .init(history: [(start, "chore: start"), (featSha, "feat: seed packets"), (appMerge, "Merge pull request #42")])
        gh.prs[appPR] = (appMerge, ago(10))
        let why = "Adds seed packets without changing anything that exists."
        let agent = FakeAgent(why: why)

        // The board: the standalone card in Done, with the PR the dispatcher recorded.
        let lone = card("aaaa1111", "[Garden] Seed packets", desc: "Type: build\nRepo: \(app)\n\n## Goal\nSell seed packets", active: ago(15))
        let other = card("bbbb2222", "[Garden] Beds part", desc: "Topic: Beds\nRepo: \(app)", active: ago(15))
        let dispatcher = DispatcherData(cards: [
            "id-aaaa1111": CardState(shortLink: "aaaa1111", repo: app, phase: .done, doneAt: ago(15), pr: appPR),
            "id-bbbb2222": CardState(shortLink: "bbbb2222", repo: app, phase: .done, doneAt: ago(15), pr: URL(string: "https://github.com/\(app)/pull/43")!),
        ])
        let board = buildSnapshot(trello: [TrelloList(name: "Done", cards: [lone, other])], dispatcher: dispatcher, t3: nil, now: noon)

        let trello = FakeTrello()
        let posted = try await refresh(board: board, home: home, gh: gh, agent: agent, trello: trello)
        let url = "https://github.com/\(app)/releases/tag/v1.3.0"
        let line = "Released: \(app)@v1.3.0 \(url)"
        try #require(posted.count == 1)
        #expect(posted[0].card == "id-aaaa1111")
        #expect(posted[0].line == line)
        // Read back from Trello: the line is on the standalone card only.
        #expect(try trello.comments("id-aaaa1111").map(\.text) == [line])
        #expect(try trello.comments("id-bbbb2222").isEmpty) // a feature's card is not standalone
        #expect(try trello.comments("id-aaaa1111").flatMap { parseReleaseLines($0.text) } == [.released(repo: app, tag: "v1.3.0", url: url)])

        // One published release (no draft), on the merge sha, above v1.2.0, with the agent's why in the notes.
        try #require(gh.creates.count == 1)
        let create = gh.creates[0]
        #expect(Array(create.prefix(8)) == ["gh", "release", "create", "v1.3.0", "--repo", app, "--target", appMerge])
        #expect(!create.contains("--draft"))
        #expect(create.contains("--latest"))
        let notes = try #require(create.firstIndex(of: "--notes").map { create[$0 + 1] })
        #expect(notes.contains("Level: minor"))
        #expect(notes.contains(why))
        #expect(notes.contains("- \(featSha.prefix(7)) feat: seed packets"))
        try #require(agent.count == 1)
        #expect(agent.prompts[0].contains("The commits since v1.2.0:"))
        #expect(gh.commands.allSatisfy { $0.first == "gh" })

        // A second refresh reads the line back from the card and does nothing.
        let before = gh.commands.count
        #expect(try await refresh(board: board, home: home, gh: gh, agent: agent, trello: trello).isEmpty)
        #expect(gh.creates.count == 1)
        #expect(gh.commands.count == before)
        #expect(agent.count == 1)
        #expect(try trello.comments("id-aaaa1111").map(\.text) == [line])

        // Even with the line lost (a Trello without it), the release already on the merge sha is found and none is created.
        let lost = FakeTrello()
        let again = try await refresh(board: board, home: home, gh: gh, agent: agent, trello: lost)
        #expect(again.map(\.card) == ["id-aaaa1111"])
        #expect(again.map(\.line) == [line])
        #expect(try lost.comments("id-aaaa1111").map(\.text) == [line])
        #expect(gh.creates.count == 1)
        #expect(agent.count == 1)
    }

    @Test("S4 approved delivery releases each merged repo and the deliverable shows the links") func deliveryRelease() async throws {
        for refused in [false, true] {
            let home = Home()
            defer { home.remove() }
            home.saveRules("Garden", release: true, at: ago(60))
            let gh = FakeGitHub()
            gh.repos[api] = .init(history: [(start, "chore: start"), (apiMerge, "feat: garden beds api")])
            gh.repos[app] = .init(history: [(start, "chore: start"), (appMerge, "feat: garden beds screen")])
            gh.prs = [apiPR: (apiMerge, ago(12)), appPR: (appMerge, ago(10))]
            if refused { gh.refuse = [app] }
            let agent = FakeAgent(why: "Adds garden beds.")

            // The prod stage card of a single PR delivery, approved and in Done, with the dispatcher's Merged: lines on it.
            let prod = card("cccc3333", "[Garden] Garden beds: prod", desc: "Topic: Beds\nStage: prod\nRepo: \(api)", active: ago(5))
            let board = buildSnapshot(trello: [TrelloList(name: "Done", cards: [prod])], dispatcher: DispatcherData(), t3: nil, now: noon)
            var d = Deliverable(project: "Garden", feature: "Beds", name: "Garden beds")
            d.singlePR = true
            d.stages = [Stage(kind: .dev, card: "id-dev"), Stage(kind: .prod, card: "id-cccc3333")]
            let trello = FakeTrello()
            let merged = "Merged: \(api)#7@\(apiMerge)\nMerged: \(app)#42@\(appMerge)"
            trello.seed("id-cccc3333", merged, at: ago(8))

            let posted = try await refresh(board: board, deliverables: [d], home: home, gh: gh, agent: agent, trello: trello)
            let apiURL = "https://github.com/\(api)/releases/tag/v1.3.0", appURL = "https://github.com/\(app)/releases/tag/v1.3.0"
            try #require(posted.count == 2)
            #expect(posted.map(\.card) == ["id-cccc3333", "id-cccc3333"])
            #expect(posted[0].line == "Released: \(api)@v1.3.0 \(apiURL)")
            try #require(gh.creates.count == 2)
            #expect(gh.creates.allSatisfy { !$0.contains("--draft") && $0.contains("--latest") })
            #expect(Array(gh.creates[0].prefix(8)) == ["gh", "release", "create", "v1.3.0", "--repo", api, "--target", apiMerge])
            #expect(Array(gh.creates[1].prefix(8)) == ["gh", "release", "create", "v1.3.0", "--repo", app, "--target", appMerge])

            // The Deliverables screen reads the prod card's comments back from Trello: one row per repo.
            let lines = try trello.comments("id-cccc3333").map(\.text)
            #expect(Set(lines) == Set([merged] + posted.map(\.line)))
            let rows = deliveryReleaseRows(comments: lines)
            if refused {
                #expect(posted[1].line == "Not released: \(app): HTTP 403: Resource not accessible by integration")
                #expect(Set(rows.map(\.repo)) == [api, app])
                #expect(rows.first { $0.repo == api } == DeliveryReleaseRow(repo: api, text: "Release v1.3.0", url: URL(string: apiURL)))
                #expect(rows.first { $0.repo == app } == DeliveryReleaseRow(repo: app, text: "Not released: HTTP 403: Resource not accessible by integration", url: nil))
                #expect(rows.filter(\.released).count == 1)
            } else {
                #expect(posted[1].line == "Released: \(app)@v1.3.0 \(appURL)")
                #expect(Set(rows.map(\.repo)) == [api, app])
                #expect(rows.first { $0.repo == api } == DeliveryReleaseRow(repo: api, text: "Release v1.3.0", url: URL(string: apiURL)))
                #expect(rows.first { $0.repo == app } == DeliveryReleaseRow(repo: app, text: "Release v1.3.0", url: URL(string: appURL)))
            }

            // Every repo has its line on the card now: a second refresh makes nothing, the refused one included.
            let creates = gh.creates.count
            #expect(try await refresh(board: board, deliverables: [d], home: home, gh: gh, agent: agent, trello: trello).isEmpty)
            #expect(gh.creates.count == creates)
        }
    }

    @Test("S5 free-text rule reaches the card agent and the chat") func freeTextRule() throws {
        let home = Home()
        defer { home.remove() }
        home.saveRules("Garden", release: false, text: "Every commit in Portuguese", at: ago(30))

        // What the app hands every agent of the project, read from the file the Rules screen wrote.
        let book = ProjectRulesBook.load(url: home.rules)
        let block = try #require(projectRulesBlock(project: "Garden", rules: book["Garden"]))
        #expect(block.contains("- Every commit in Portuguese"))
        #expect(projectRulesBlock(project: "Tiny Blog", rules: book["Tiny Blog"]) == nil)

        let material = ChatMaterial(project: "Garden", cards: [], claude: URL(fileURLWithPath: "/usr/bin/true"),
                                    support: home.root, projectRules: block)
        let chat = chatPrompt(material: material, context: ChatScreenContext(screen: "Board", project: "Garden"),
                              filesFolder: home.root.appendingPathComponent("files"), question: "What are the project's rules?")
        #expect(chat.contains("- Every commit in Portuguese"))
        #expect(chat.contains("When asked what the project's rules are, quote these lines."))

        let planner = plannerPrompt(project: "Garden", deliverable: DeliverableDraft(feature: "Beds", name: "Garden beds", promise: "Beds can be planted"),
                                    research: [], repos: [app], existing: [], history: [], projectRules: block)
        #expect(planner.contains(block))
        let interview = interviewerPrompt(project: "Garden", description: "Garden beds", attachments: [], repos: [app], history: "", projectRules: block)
        #expect(interview.contains(block))
        let draft = taskDraftPrompt(project: "Garden", repo: app, request: "Add seed packets", cards: [], projectRules: block)
        #expect(draft.contains(block))
    }
}
