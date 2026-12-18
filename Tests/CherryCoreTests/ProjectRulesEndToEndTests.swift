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

/// One refresh as the app runs it: the rules read from disk, the due jobs (standalone and the delivery's), oldest merge
/// first, each line commented on its card.
private func refresh(board: BoardSnapshot, deliverables: [Deliverable] = [], home: Home, gh: FakeGitHub, agent: FakeAgent,
                     comments: inout [String: [TrelloComment]]) async -> [String] {
    let rules = ProjectRulesBook.load(url: home.rules), tasks = board.releaseCandidates
    let jobs = releaseJobsToRun(tasks: tasks, rules: rules, comments: comments, running: [])
        + deliverables.flatMap { dueDeliveryReleases(deliverable: $0, tasks: tasks, comments: comments, rules: rules) }
    var posted: [String] = []
    for job in orderReleaseJobs(jobs, runner: gh).run {
        if let line = await runReleaseJob(job, runner: gh, ask: agent.ask, lockFolder: home.locks) {
            posted.append(line); comments[job.card, default: []].append(TrelloComment(at: noon, text: line))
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

        var comments: [String: [TrelloComment]] = [:]
        let posted = await refresh(board: board, home: home, gh: gh, agent: agent, comments: &comments)
        let url = "https://github.com/\(app)/releases/tag/v1.3.0"
        #expect(posted == ["Released: \(app)@v1.3.0 \(url)"])
        #expect(comments["id-aaaa1111"]?.map(\.text) == ["Released: \(app)@v1.3.0 \(url)"])
        #expect(comments["id-bbbb2222"] == nil) // a feature's card is not standalone
        #expect(parseReleaseLines(posted[0]) == [.released(repo: app, tag: "v1.3.0", url: url)])

        // One release, on the merge sha, above v1.2.0, with the agent's why in the notes.
        let create = try #require(gh.creates.first)
        #expect(gh.creates.count == 1)
        #expect(Array(create.prefix(8)) == ["gh", "release", "create", "v1.3.0", "--repo", app, "--target", appMerge])
        let notes = try #require(create.firstIndex(of: "--notes").map { create[$0 + 1] })
        #expect(notes.contains("Level: minor"))
        #expect(notes.contains(why))
        #expect(notes.contains("- \(featSha.prefix(7)) feat: seed packets"))
        #expect(agent.count == 1)
        #expect(agent.prompts[0].contains("The commits since v1.2.0:"))
        #expect(gh.commands.allSatisfy { $0.first == "gh" })

        // A second refresh finds the line on the card and does nothing.
        let before = gh.commands.count
        #expect(await refresh(board: board, home: home, gh: gh, agent: agent, comments: &comments).isEmpty)
        #expect(gh.creates.count == 1)
        #expect(gh.commands.count == before)
        #expect(agent.count == 1)

        // Even with the line lost, the release already on the merge sha is found and none is created.
        var lost: [String: [TrelloComment]] = [:]
        #expect(await refresh(board: board, home: home, gh: gh, agent: agent, comments: &lost) == posted)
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

            // The prod stage card of a single PR delivery, approved and in Done, with one Merged: line per repo.
            let prod = card("cccc3333", "[Garden] Garden beds: prod", desc: "Topic: Beds\nStage: prod\nRepo: \(api)", active: ago(5))
            let board = buildSnapshot(trello: [TrelloList(name: "Done", cards: [prod])], dispatcher: DispatcherData(), t3: nil, now: noon)
            var d = Deliverable(project: "Garden", feature: "Beds", name: "Garden beds")
            d.singlePR = true
            d.stages = [Stage(kind: .dev, card: "id-dev"), Stage(kind: .prod, card: "id-cccc3333")]
            var comments = ["id-cccc3333": [TrelloComment(at: ago(8), text: "Merged: \(api)#7@\(apiMerge)\nMerged: \(app)#42@\(appMerge)")]]

            let posted = await refresh(board: board, deliverables: [d], home: home, gh: gh, agent: agent, comments: &comments)
            let apiURL = "https://github.com/\(api)/releases/tag/v1.3.0", appURL = "https://github.com/\(app)/releases/tag/v1.3.0"
            #expect(posted.count == 2)
            #expect(posted[0] == "Released: \(api)@v1.3.0 \(apiURL)")
            #expect(gh.creates.map { Array($0.prefix(8)) }.first == ["gh", "release", "create", "v1.3.0", "--repo", api, "--target", apiMerge])

            // The Deliverables screen reads the prod card's lines: one row per repo.
            let rows = deliveryReleaseRows(comments: comments["id-cccc3333"]!.map(\.text))
            if refused {
                #expect(gh.creates.count == 2)
                #expect(posted[1] == "Not released: \(app): HTTP 403: Resource not accessible by integration")
                #expect(rows == [DeliveryReleaseRow(repo: api, text: "Release v1.3.0", url: URL(string: apiURL)),
                                 DeliveryReleaseRow(repo: app, text: "Not released: HTTP 403: Resource not accessible by integration", url: nil)])
                #expect(rows.filter(\.released).count == 1)
            } else {
                #expect(gh.creates.count == 2)
                #expect(Array(gh.creates[1].prefix(8)) == ["gh", "release", "create", "v1.3.0", "--repo", app, "--target", appMerge])
                #expect(posted[1] == "Released: \(app)@v1.3.0 \(appURL)")
                #expect(rows == [DeliveryReleaseRow(repo: api, text: "Release v1.3.0", url: URL(string: apiURL)),
                                 DeliveryReleaseRow(repo: app, text: "Release v1.3.0", url: URL(string: appURL))])
            }

            // Every repo has its line now: a second refresh makes nothing, the refused one included.
            let creates = gh.creates.count
            #expect(await refresh(board: board, deliverables: [d], home: home, gh: gh, agent: agent, comments: &comments).isEmpty)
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
