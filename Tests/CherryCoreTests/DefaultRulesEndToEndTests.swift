import Foundation
import Testing
@testable import CherryCore

// CF-475: each scenario of the default-off rules (release, auto-merge, refactor, lint) end to end over the real pieces of
// CF-461 to CF-474: the rules file written by the Rules… screen, the project's repos, Settings and the overrides, the risk
// gate, the merge releases and their ledger, the refactor jobs and card, the lint book, setup cards and Lint: lines. `gh` is
// a fake, files live in a temporary folder, time is `noon` and `ago(_:)`. Every repo, card and person is invented.

private let app = "acme/garden-app", api = "acme/garden-api", web = "acme/garden-web"

private func ok(_ out: String = "") -> CommandResult { CommandResult(status: 0, out: out, err: "") }
private func fail(_ err: String) -> CommandResult { CommandResult(status: 1, out: "", err: err) }
private func json(_ value: Any) -> String { String(data: try! JSONSerialization.data(withJSONObject: value), encoding: .utf8)! }
private func isoText(_ d: Date) -> String { ISO8601DateFormatter().string(from: d) }

/// A temporary home: the rules file and every ledger the app keeps next to it. Removed at the end of each test.
private struct Home {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("cf475-\(UUID().uuidString)")
    var rules: URL { projectRulesURL(home: root) }
    func remove() { try? FileManager.default.removeItem(at: root) }

    /// The Rules… screen as the owner uses it: open, flip the switches asked for, save at `at`.
    func turnOn(_ project: String, release: Bool = false, autoMerge: Bool = false, refactor: Bool = false, lint: Bool = false, at: Date) {
        var screen = ProjectRulesScreen(project: project, url: rules)
        screen.load()
        screen.release = release || screen.release
        screen.autoMerge = autoMerge || screen.autoMerge
        screen.refactor = refactor || screen.refactor
        screen.lint = lint || screen.lint
        screen.save(now: at)
        #expect(screen.problem == nil)
    }
}

private let pick = ResolvedPick(provider: "codex", model: "")

/// The Garden project as Add project… left it: two repos added for it, a third in config.json under its business.
private let garden: AddedProject = {
    func repo(_ name: String) -> AddedRepo {
        AddedRepo(business: "Garden", t3Project: "garden", localPath: "/w/\(name)", baseBranch: "main", requireCi: true, builder: pick, verifier: pick)
    }
    return AddedProject(business: "Garden", wip: 2, repos: [app: repo("garden-app"), api: repo("garden-api")])
}()
private let configRepos = [web: "Garden", "acme/tiny-blog": "Tiny Blog"]
private func gardenRepos() -> [String] { projectRepos(project: "Garden", added: garden, configRepos: configRepos) { _ in nil } }

// MARK: - S1 fakes: GitHub for the risk gate, the judge, a dispatcher folder

private let riskFixtures = packageRoot.appendingPathComponent("Tests/CherryCoreTests/Fixtures/risk-e2e")

/// GitHub for the risk gate: PRs with a head, files and green checks; risk comments are kept so they can be edited.
private final class RiskGitHub: CommandRunner, @unchecked Sendable {
    struct PR { var repo: String; var number: Int; var head: String; var files = ["src/util/date.ts"]; var comments: [(id: Int, body: String)] = []
        var url: String { "https://github.com/\(repo)/pull/\(number)" } }
    var prs: [PR] = []
    var nextID = 500
    private(set) var calls: [[String]] = []
    private let git = ProcessRunner()

    func add(_ repo: String, _ number: Int, head: String) -> String {
        prs.append(PR(repo: repo, number: number, head: head))
        return prs.last!.url
    }
    var merges: Int { calls.filter { $0.starts(with: ["gh", "pr", "merge"]) }.count }

    func run(_ args: [String], in dir: URL) -> CommandResult {
        if args.first == "git" { return git.run(args, in: dir) }
        calls.append(args)
        let missing = fail("HTTP 404: Not Found")
        if args.starts(with: ["gh", "pr"]), args.count > 3 {
            guard let pr = prs.first(where: { $0.url == args[3] }) else { return missing }
            switch args[2] {
            case "view":
                return ok(json(["number": pr.number, "title": "Date helper", "headRefOid": pr.head, "baseRefName": "main",
                                "isDraft": false, "state": "OPEN", "mergeable": "MERGEABLE"]))
            case "diff":
                return ok(pr.files.map { "diff --git a/\($0) b/\($0)\n--- a/\($0)\n+++ b/\($0)\n@@ -1 +1,2 @@\n // context\n+// changed\n" }.joined())
            case "checks":
                return ok(args.contains("--required") ? json([["name": "build"]]) : json([["name": "build", "bucket": "pass"]]))
            case "merge", "update-branch": return ok()
            default: return missing
            }
        }
        guard args.starts(with: ["gh", "api"]) else { return missing }
        if args.contains("user") { return ok("cherry-bot\n") }
        guard let path = args.first(where: { $0.hasPrefix("repos/") }) else { return missing }
        let parts = path.split(separator: "/").map(String.init)
        let repo = "\(parts[1])/\(parts[2])"
        if args.contains("--include") {
            let body = args.first { $0.hasPrefix("body=@") }.flatMap { try? String(contentsOfFile: String($0.dropFirst(6)), encoding: .utf8) } ?? ""
            if args.contains("PATCH"), let id = Int(parts.last ?? "") {
                for i in prs.indices { for j in prs[i].comments.indices where prs[i].comments[j].id == id { prs[i].comments[j].body = body } }
                return ok("HTTP/2.0 200 OK\n\n{\"id\":\(id)}")
            }
            if args.contains("POST"), let n = Int(parts[4]), let i = prs.firstIndex(where: { $0.repo == repo && $0.number == n }) {
                nextID += 1
                prs[i].comments.append((nextID, body))
                return ok("HTTP/2.0 201 Created\n\n{\"id\":\(nextID)}")
            }
            return missing
        }
        if parts.count == 6, parts[3] == "issues", parts[5] == "comments", let n = Int(parts[4]) {
            let all = (prs.first { $0.repo == repo && $0.number == n }?.comments ?? [])
                .map { ["id": $0.id, "user": ["login": "cherry-bot"], "body": $0.body] as [String: Any] }
            return ok(json([all]))
        }
        if parts.count == 6, parts[3] == "pulls", parts[5] == "files", let n = Int(parts[4]) {
            return ok((prs.first { $0.repo == repo && $0.number == n }?.files ?? []).joined(separator: "\n") + "\n")
        }
        if parts.count > 3, parts[3] == "compare" { return ok("0\n") }
        return missing
    }
}

/// The judge answers the fixture's verdict: small and two-way.
private final class SmallTwoWayJudge: JudgeRunner, @unchecked Sendable {
    func run(_ call: JudgeCall) async -> JudgeRunOutcome {
        let verdict = (try? String(contentsOf: riskFixtures.appendingPathComponent("verdict.json"), encoding: .utf8)) ?? ""
        let data = try! JSONSerialization.data(withJSONObject: ["type": "result", "is_error": false, "result": verdict])
        return .finished(CommandResult(status: 0, out: String(data: data, encoding: .utf8)!, err: ""))
    }
}

/// A dispatcher folder with the overrides Cherry Flow writes for `settings`, and a real git worktree whose HEAD is the PRs' head.
private struct Dispatcher {
    let root: URL, dir: URL, overridesURL: URL, worktree: URL, claude: URL
    let overrides: DispatcherOverrides
    let gh = RiskGitHub()
    let judge = SmallTwoWayJudge()

    init(settings: AppSettings, under home: Home) throws {
        let fm = FileManager.default
        root = home.root.appendingPathComponent("dispatcher-world")
        dir = root.appendingPathComponent("dispatcher")
        worktree = root.appendingPathComponent("garden-dsp-e2e")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        try #"{"repos":{}}"#.write(to: dir.appendingPathComponent("config.json"), atomically: true, encoding: .utf8)
        overrides = dispatcherOverridesReadingLocks(settings: settings, projects: [:], vaultFolders: [:], dispatcherDir: dir) { _ in nil }
        overridesURL = root.appendingPathComponent("dispatcher-overrides.json")
        try JSONEncoder().encode(overrides).write(to: overridesURL)
        // `cp -R`, not FileManager.copyItem: on Linux, copyItem also copies the folder's attributes and fails with EPERM
        // while another suite copies the same fixture at the same time.
        let copy = ProcessRunner().run(["cp", "-R", riskFixtures.appendingPathComponent("repo").path, worktree.path], in: root)
        try #require(copy.status == 0, "\(copy.err)")
        claude = root.appendingPathComponent("claude")
        try "#!/bin/sh\nexit 1\n".write(to: claude, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: claude.path)
        for args in [["init", "-q", "-b", "main"], ["add", "."], ["commit", "-q", "-m", "date helper"]] {
            let r = ProcessRunner().run(["git", "-c", "user.name=Test", "-c", "user.email=test@example.invalid", "-c", "commit.gpgsign=false"] + args,
                                        in: worktree)
            try #require(r.status == 0, "\(r.err)")
        }
    }

    var head: String { ProcessRunner().run(["git", "rev-parse", "HEAD"], in: worktree).out.trimmingCharacters(in: .whitespacesAndNewlines) }

    func gate(_ url: String) async -> RiskOutput {
        let req = RiskRequest(mode: .gate, dir: dir.path, overridesPath: overridesURL.path, card: "e2e1", prURL: url, kind: .task,
                              worktree: worktree.path, verifiedHead: head, allowed: true,
                              judge: riskJudgeDefaultFallback, fallback: riskJudgeDefaultFallback)
        return await riskRefresh(req, runner: gh, clock: { noon }, sleep: { _ in }, judgeRunner: judge,
                                 environment: [RISK_JUDGE_CLAUDE_ENV: claude.path, "PATH": "/usr/bin:/bin", "HOME": "/Users/someone"])
    }
}

// MARK: - S2 fake: GitHub for merge releases

/// GitHub for acme/garden-app: v1.0.0 on the first commit, then one commit per merged PR, oldest first.
private final class ReleaseGitHub: CommandRunner, @unchecked Sendable {
    private let repo = app
    private let start = String(repeating: "0", count: 40)
    private var history: [(sha: String, subject: String)]
    private var prs: [(number: Int, title: String, sha: String, at: Date)] = []
    private var tags: [(name: String, sha: String)]
    private var releases = ["v1.0.0"]
    private(set) var commands: [[String]] = []
    private let lock = NSLock()

    init() {
        history = [(start, "chore: start")]
        tags = [("v1.0.0", start)]
    }
    func merge(_ number: Int, _ sha: String, _ at: Date, title: String) {
        lock.withLock { history.append((sha, "feat: \(title.lowercased())")); prs.append((number, title, sha, at)) }
    }
    var creates: [[String]] { lock.withLock { commands.filter { $0.starts(with: ["gh", "release", "create"]) } } }
    func run(_ args: [String], in dir: URL) -> CommandResult { lock.withLock { answer(args) } }

    private func answer(_ args: [String]) -> CommandResult {
        commands.append(args)
        if args.starts(with: ["gh", "pr", "list", "--repo", repo]) {
            // GitHub's search: only PRs merged at or after the `merged:>=` date.
            let since = args.first { $0.hasPrefix("merged:>=") }.flatMap { ISO8601DateFormatter().date(from: String($0.dropFirst(9))) } ?? .distantPast
            return ok(json(prs.filter { $0.at >= since }.map {
                ["number": $0.number, "title": $0.title, "body": "", "mergeCommit": ["oid": $0.sha], "mergedAt": isoText($0.at)] as [String: Any]
            }))
        }
        if args.starts(with: ["gh", "release", "list", "--repo", repo]) { return ok(json(releases.reversed().map { ["tagName": $0] })) }
        if args.starts(with: ["gh", "release", "view"]) {
            let tag = args[3]
            guard releases.contains(tag) else { return fail("release not found") }
            if args.last == "targetCommitish" { return ok(json(["targetCommitish": tags.first { $0.name == tag }!.sha])) }
            return ok(json(["url": "https://github.com/\(repo)/releases/tag/\(tag)"]))
        }
        if args.starts(with: ["gh", "api", "repos/\(repo)/tags"]) { return ok(tags.map { "\($0.name) \($0.sha)\n" }.joined()) }
        if args.starts(with: ["gh", "api", "repos/\(repo)/releases/latest"]) { return ok(json(["tag_name": releases.last!])) }
        if args.count > 2, args[0...1] == ["gh", "api"], args[2].hasPrefix("repos/\(repo)/compare/") {
            let refs = args[2].dropFirst("repos/\(repo)/compare/".count).split(separator: "?")[0].components(separatedBy: "...")
            let baseSha = tags.first { $0.name == refs[0] }?.sha ?? refs[0]
            guard let b = history.firstIndex(where: { $0.sha == baseSha }), let h = history.firstIndex(where: { $0.sha == refs[1] }) else {
                return fail("no such ref")
            }
            let commits = h > b ? Array(history[(b + 1)...h]) : []
            return ok(json([["commits": commits.map { ["sha": $0.sha, "commit": ["message": $0.subject]] }]]))
        }
        if args.starts(with: ["gh", "release", "create"]) {
            let target = args[args.firstIndex(of: "--target")! + 1]
            tags.append((args[3], target)); releases.append(args[3])
            return ok()
        }
        return fail("unexpected: \(args.joined(separator: " "))")
    }
}

// MARK: - S3 and S4 fake: answers by command prefix

private final class FakeRunner: CommandRunner, @unchecked Sendable {
    var rules: [([String], CommandResult)]
    private(set) var commands: [[String]] = []
    init(_ rules: [([String], CommandResult)] = []) { self.rules = rules }
    func run(_ args: [String], in dir: URL) -> CommandResult {
        commands.append(args)
        return rules.first { args.starts(with: $0.0) }?.1 ?? fail("no rule for \(args.joined(separator: " "))")
    }
}

private func task(_ id: String, list: ListKind, repo: String?, pr: URL? = nil, topic: String? = nil, stage: StageKind? = nil,
                  refactorOf: String? = nil, created: Date? = nil, lintSetup: Bool = false) -> TaskItem {
    var t = TaskItem(id: id, shortLink: "s-\(id)", url: URL(string: "cherryflow://card/\(id)")!, project: "Garden", title: "A task",
                     topic: topic, list: list, phase: nil, status: "", running: false, stuck: nil, since: nil, lastActivity: nil, repo: repo, pr: pr)
    t.cardRepo = repo; t.stage = stage; t.refactorOf = refactorOf; t.created = created; t.lintSetup = lintSetup
    return t
}
private func prURL(_ repo: String, _ n: Int) -> URL { URL(string: "https://github.com/\(repo)/pull/\(n)")! }

/// A `gh pr view --json headRefOid,statusCheckRollup` answer with one lint check run.
private func lintView(_ head: String, _ conclusion: String) -> CommandResult {
    ok(#"{"headRefOid":"\#(head)","statusCheckRollup":[{"__typename":"CheckRun","name":"build","status":"COMPLETED","conclusion":"SUCCESS"},{"__typename":"CheckRun","name":"lint","status":"COMPLETED","conclusion":"\#(conclusion)"}]}"#)
}

private let lintWorkflow = """
name: CI
on: [pull_request]
jobs:
  test:
    runs-on: ubuntu-latest
    steps:
      - run: swift test
  lint:
    runs-on: ubuntu-latest
    steps:
      - name: Run linter
        run: swiftlint --strict
"""

private func tree(_ paths: String...) -> CommandResult {
    ok(json(["tree": paths.map { ["path": $0, "type": "blob"] }, "truncated": false]))
}

@Suite struct DefaultRulesEndToEndTests {
    @Test("S1 auto-merge turned on in Rules… switches on every repo of the project, and a repo turned off by hand gets no auto-merge")
    func autoMergeEveryRepo() async throws {
        let home = Home()
        defer { home.remove() }

        // No rules file yet: the screen opens with the four rules off.
        var screen = ProjectRulesScreen(project: "Garden", url: home.rules)
        screen.load()
        #expect(screen.problem == nil)
        #expect([screen.release, screen.autoMerge, screen.refactor, screen.lint] == [false, false, false, false])
        #expect(!screen.canSave)

        // Turn auto-merge on and save; the file keeps it, and only it.
        screen.autoMerge = true
        screen.save(now: ago(30))
        #expect(screen.problem == nil)
        let book = ProjectRulesBook.load(url: home.rules)
        #expect(book["Garden"] == ProjectRules(autoMerge: true, autoMergeSince: ago(30)))

        // Save tells Settings: every repo of the project gets auto-merge, marked as the rule's; another business's repo doesn't.
        let repos = gardenRepos()
        #expect(repos == [api, app, web])
        var settings = autoMergeRuleSettings(repos: repos, settings: AppSettings(), old: false, new: book["Garden"]?.autoMerge ?? false)
        for repo in repos {
            #expect(settings.repos[repo]?.autoMerge == true, "\(repo)")
            #expect(settings.repos[repo]?.autoMergeByRule == true, "\(repo)")
        }
        #expect(settings.repos["acme/tiny-blog"] == nil)
        // The app's Save path picks the same repos.
        let viaSave = autoMergeRuleApply(project: "Garden", old: nil, new: book["Garden"], settings: AppSettings(),
                                         repos: ProjectRepoInputs(added: garden, configRepos: configRepos) { _ in nil })
        #expect(viaSave == settings)

        // In Settings one repo is turned off by hand.
        settings.repos[web]?.autoMerge = false

        // The overrides the dispatcher reads: autoMerge true for the other two only.
        let d = try Dispatcher(settings: settings, under: home)
        #expect(d.overrides.repos[app]?.autoMerge == true)
        #expect(d.overrides.repos[api]?.autoMerge == true)
        #expect(d.overrides.repos[web]?.autoMerge == false)

        // The risk gate with today's criterion: a small, green, two-way PR of a repo still on is merged at its head.
        let head = d.head
        let appPR = d.gh.add(app, 12, head: head)
        let merged = await d.gate(appPR)
        #expect(merged.action == .merge)
        #expect(merged.eligible)
        #expect(merged.head == head)
        #expect(merged.cardText.contains("two-way, small"))

        // The same PR in the repo turned off by hand: no auto-merge.
        let webPR = d.gh.add(web, 13, head: head)
        let off = await d.gate(webPR)
        #expect(off.decision == .off)
        #expect(off.action == RiskOutput.Action.none)
        #expect(!off.eligible)
        // The gate only decides; it never merges on its own.
        #expect(d.gh.merges == 0)
    }

    @Test("S2 a delivery task's PR merged after release was turned on makes one release on its merge sha, once")
    func releaseOnEveryMerge() async throws {
        let home = Home()
        defer { home.remove() }
        let early = String(repeating: "a", count: 40), task = String(repeating: "b", count: 40)
        let gh = ReleaseGitHub()
        // The delivery was under way: its first task merged before the rule was on.
        gh.merge(6, early, ago(120), title: "Delivery task: garden beds api")
        home.turnOn("Garden", release: true, at: ago(60))
        let rules = ProjectRulesBook.load(url: home.rules)
        #expect(rules["Garden"]?.release == true)
        #expect(rules["Garden"]?.releaseSince == ago(60))
        #expect(rules["Garden"]?.autoMerge == false && rules["Garden"]?.refactor == false && rules["Garden"]?.lint == false)
        // Its next task merges into the base now.
        gh.merge(7, task, ago(10), title: "Delivery task: garden beds screen")

        // The app's refresh: the project's repos with their base, the ledger on disk. Only garden-app has merges.
        let releaseRepos = ["Garden": [ReleaseRepo(repo: app, base: garden.repos[app]?.baseBranch)]]
        let ledgerURL = releaseMergesURL(home: home.root)
        let locks = home.root.appendingPathComponent("release-locks")
        func pass() async -> [String] {
            var ledger = ReleaseMergeLedger.load(url: ledgerURL)
            let jobs = dueMergeReleases(rules: rules, repos: releaseRepos, ledger: &ledger, runner: gh)
            var out: [String] = []
            for job in jobs {
                let value = await publishMergeRelease(job: job, isNewest: mergeReleaseIsNewest(job, in: jobs), runner: gh,
                                                      ask: { _ in #"{"level":"minor","why":"Adds garden beds.","commits":["\#(task.prefix(7))"]}"# },
                                                      sleep: { _ in }, ledger: &ledger, lockFolder: locks)
                out.append(value ?? "nil")
            }
            try? ledger.save(url: ledgerURL)
            return out
        }

        #expect(await pass() == ["v1.1.0"])
        try #require(gh.creates.count == 1)
        #expect(gh.creates[0].starts(with: ["gh", "release", "create", "v1.1.0", "--repo", app, "--target", task]))
        #expect(!gh.creates[0].contains("--draft"))
        #expect(ReleaseMergeLedger.load(url: ledgerURL).value(repo: app, sha: task) == "v1.1.0")
        #expect(ReleaseMergeLedger.load(url: ledgerURL).value(repo: app, sha: early) == nil)

        // The next refresh reads the ledger: nothing new.
        #expect(await pass() == [])
        #expect(gh.creates.count == 1)
    }

    @Test("S3 a delivery planned before refactor was on, finishing after, gets one To Do refactor card with only its PRs' files")
    func refactorAfterDelivery() throws {
        let home = Home()
        defer { home.remove() }
        var d = Deliverable(id: "D1", project: "Garden", feature: "Beds", name: "Garden beds")
        d.plannedAt = ago(600)
        d.cards = ["c1": SeenCard(title: "Beds api", shortLink: "s-c1", stage: .done, started: true),
                   "c2": SeenCard(title: "Beds screen", shortLink: "s-c2", stage: .done, started: true),
                   "prod": SeenCard(title: "Garden beds: prod", shortLink: "s-prod", stage: .done, started: true)]
        d.stages = [Stage(kind: .local, card: "local", decided: .approved), Stage(kind: .prod, card: "prod")]
        home.turnOn("Garden", refactor: true, at: ago(60))
        let rules = ProjectRulesBook.load(url: home.rules)
        #expect(rules["Garden"]?.refactor == true && rules["Garden"]?.refactorSince == ago(60))

        // Two task PRs of the delivery in garden-app, merged long ago; the prod card reaches Done after the rule was on.
        var tasks = [task("c1", list: .done, repo: app, pr: prURL(app, 7), topic: "Beds"),
                     task("c2", list: .done, repo: app, pr: prURL(app, 8), topic: "Beds"),
                     task("prod", list: .done, repo: nil, topic: "Beds", stage: .prod)]
        let data = DispatcherData(cards: ["c1": CardState(shortLink: "s-c1", repo: app, phase: .done, doneAt: ago(300), pr: prURL(app, 7)),
                                          "c2": CardState(shortLink: "s-c2", repo: app, phase: .done, doneAt: ago(200), pr: prURL(app, 8)),
                                          "prod": CardState(shortLink: "s-prod", repo: nil, phase: .done, doneAt: ago(10))])
        let gh = FakeRunner([
            (["gh", "pr", "view", "7", "--repo", app], ok(#"{"files":[{"path":"Sources/Beds/BedsAPI.swift"},{"path":"Sources/Beds/Bed.swift"}]}"#)),
            (["gh", "pr", "view", "8", "--repo", app], ok(#"{"files":[{"path":"Sources/Beds/BedsView.swift"},{"path":"Sources/Beds/Bed.swift"}]}"#)),
            (["gh", "pr", "view", "9", "--repo", app], ok(#"{"files":[{"path":"Sources/Other/NotThisDelivery.swift"}]}"#)),
        ])
        let ledgerURL = refactorLedgerURL(home: home.root)

        // The app's refresh: due jobs, the delivery's PRs, their files, `startedAt` first, then the card request.
        var ledger = RefactorLedger.load(url: ledgerURL)
        let jobs = dueRefactors(deliverables: [d], tasks: tasks, dispatcher: data, rules: rules, ledger: &ledger, now: noon)
        try #require(jobs == [RefactorJob(project: "Garden", deliverable: "D1", feature: "Beds", repo: app, finishedAt: ago(10))])
        let prs = refactorPRs(job: jobs[0], deliverable: d, tasks: tasks, dispatcher: data)
        #expect(prs == [7, 8])
        let files = refactorFiles(repo: app, prs: prs, runner: gh)
        #expect(files == ["Sources/Beds/BedsAPI.swift", "Sources/Beds/Bed.swift", "Sources/Beds/BedsView.swift"])
        #expect(!gh.commands.contains { $0.contains("9") })
        ledger[project: "Garden", deliverable: "D1"] = RefactorLedger.Entry(startedAt: noon)
        try ledger.save(url: ledgerURL)

        let title = refactorCardTitle(project: "Garden", feature: "Beds", repo: app)
        let desc = refactorCardDesc(project: "Garden", repo: app, deliverable: "D1", files: files)
        let request = CherryWriter().createTask(list: .toDo, title: title, desc: desc, agent: refactorAgentName)
        #expect(request.httpMethod == "POST")
        #expect(request.url?.path == "/agent/tasks")
        let bodyData = try #require(request.httpBody)
        let body = try #require(try JSONSerialization.jsonObject(with: bodyData) as? [String: String])
        #expect(body["list"] == "To Do")
        #expect(body["agent"] == refactorAgentName)
        #expect(body["title"] == "[Garden] Refactor Beds in \(app)")
        let sent = try #require(body["desc"])
        #expect(refactorOfLine(sent) == "D1")
        #expect(sent.contains("Repo: \(app) · Path: Sources/Beds/BedsAPI.swift, Sources/Beds/Bed.swift, Sources/Beds/BedsView.swift\n"))
        #expect(!sent.contains("NotThisDelivery"))
        #expect(!sent.contains("Topic:"))

        // Second refresh: the ledger already has the start; nothing new.
        var again = RefactorLedger.load(url: ledgerURL)
        #expect(dueRefactors(deliverables: [d], tasks: tasks, dispatcher: data, rules: rules, ledger: &again, now: noon.addingTimeInterval(60)).isEmpty)

        // The refactor card reaches the board and then Done; even with the ledger lost it stops a second card, and being a
        // refactor card in Done it never forms a delivery of its own.
        tasks.append(task("r1", list: .done, repo: app, pr: prURL(app, 9), refactorOf: "D1"))
        var lost = RefactorLedger()
        #expect(dueRefactors(deliverables: [d], tasks: tasks, dispatcher: data, rules: rules, ledger: &lost, now: noon.addingTimeInterval(120)).isEmpty)
        var withCard = d
        withCard.cards["r1"] = SeenCard(title: title, shortLink: "s-r1", stage: .done, started: true)
        var lostToo = RefactorLedger()
        #expect(dueRefactors(deliverables: [withCard], tasks: tasks, dispatcher: data, rules: rules, ledger: &lostToo, now: noon.addingTimeInterval(180)).isEmpty)
    }

    @Test("S4 lint on: a repo without lint gets a setup card, a red lint check blocks Done until a new head is green, a local linter goes to CI")
    func lintRequired() throws {
        let home = Home()
        defer { home.remove() }
        let a = app, b = api, c = web
        home.turnOn("Garden", lint: true, at: ago(60))
        let rules = ProjectRulesBook.load(url: home.rules)
        #expect(rules["Garden"]?.lint == true && rules["Garden"]?.lintSince == ago(60))

        // Each repo's tree as GitHub has it on main.
        let gh = FakeRunner([
            (["gh", "api", "repos/\(a)/git/trees/main?recursive=1"], tree("scripts/check-private.sh", "Sources/App.swift", "Package.swift")),
            (["gh", "api", "repos/\(b)/git/trees/main?recursive=1"], tree(".github/workflows/ci.yml", "Sources/API.swift", "Package.swift")),
            (["gh", "api", "-H", "Accept: application/vnd.github.raw", "repos/\(b)/contents/.github/workflows/ci.yml?ref=main"], ok(lintWorkflow)),
            (["gh", "api", "repos/\(c)/git/trees/main?recursive=1"], tree(".swiftlint.yml", "Sources/Web.swift", "Package.swift")),
        ])
        let bookURL = lintBookURL(home: home.root)
        var book = LintBook.load(url: bookURL)
        let repos = gardenRepos()
        for repo in reposToRead(repos: repos, book: book, now: noon) {
            let lint = try #require(readRepoLint(repo: repo, base: "main", runner: gh), "\(repo)")
            book[repo: repo] = LintBook.Entry(lint: lint, readAt: noon)
        }
        try book.save(url: bookURL)
        book = LintBook.load(url: bookURL)
        #expect(book[repo: a]?.lint == .missing)
        #expect(book[repo: b]?.lint == .configured(command: "swiftlint --strict", check: "lint"))
        #expect(book[repo: c]?.lint == .configured(command: "swiftlint", check: nil))

        // A: set lint up. C: put its linter in CI. B: nothing to set up.
        let jobs = dueLintSetups(project: "Garden", repos: repos, book: book, boardDescs: [], rules: rules["Garden"])
        #expect(jobs == [LintSetupJob(project: "Garden", repo: a, kind: .setup, command: nil),
                         LintSetupJob(project: "Garden", repo: c, kind: .ci, command: "swiftlint")])
        let descs = jobs.map(lintSetupCardDesc)
        #expect(lintSetupRepo(descs[0]) == a)
        #expect(lintSetupCardTitle(job: jobs[0]) == "[Garden] Set up lint in \(a)")
        #expect(lintSetupCardTitle(job: jobs[1]) == "[Garden] Run lint in CI for \(c)")
        #expect(descs[1].contains("Current lint command: `swiftlint`."))
        // Once the cards are on the board, the next refresh makes none.
        #expect(dueLintSetups(project: "Garden", repos: repos, book: book, boardDescs: descs, rules: rules["Garden"]).isEmpty)

        // B's new card: its PR's lint check fails on the first head.
        let bCard = task("b1", list: .verifying, repo: b, pr: prURL(b, 21), created: ago(20))
        let setupCard = task("a1", list: .toDo, repo: a, pr: prURL(a, 22), created: ago(5), lintSetup: true)
        let cCard = task("c1", list: .verifying, repo: c, pr: prURL(c, 23), created: ago(20))
        let read = lintReadJobs(tasks: [bCard, setupCard, cCard], rules: rules, book: book)
        #expect(read == [LintReadJob(card: "b1", repo: b, pr: 21, lint: book[repo: b]!.lint)])

        let pr = ["gh", "pr", "view", "21", "--repo", b]
        gh.rules.insert((pr, lintView("1111111", "FAILURE")), at: 0)
        var comments: [TrelloComment] = []
        let red = try #require(lintReadLine(job: read[0], comments: comments, runner: gh))
        #expect(red == "Lint: \(b): red @1111111: check lint is FAILURE")
        comments.append(TrelloComment(at: ago(4), text: red))
        #expect(lintDoneProblem(repo: b, lint: book[repo: b]!.lint, comments: comments)?.contains("is red @1111111") == true)
        // The same head and verdict again: no second line.
        #expect(lintReadLine(job: read[0], comments: comments, runner: gh) == nil)

        // A push: the new head's lint check passes.
        gh.rules[0] = (pr, lintView("2222222", "SUCCESS"))
        let green = try #require(lintReadLine(job: read[0], comments: comments, runner: gh))
        #expect(green == "Lint: \(b): green @2222222")
        comments.append(TrelloComment(at: ago(2), text: green))
        #expect(lintDoneProblem(repo: b, lint: book[repo: b]!.lint, comments: comments) == nil)

        // C's lint has no CI check: the app reads nothing, and only the builder's local green line lets the card go.
        let before = gh.commands.count
        #expect(readLintVerdict(repo: c, pr: 23, lint: book[repo: c]!.lint, runner: gh) == nil)
        #expect(gh.commands.count == before)
        #expect(lintDoneProblem(repo: c, lint: book[repo: c]!.lint, comments: [])?.contains("(local: swiftlint)") == true)
        let local = lintLine(repo: c, head: "3333333", verdict: .green, local: "swiftlint")
        #expect(local == "Lint: \(c): green @3333333 (local: swiftlint)")
        #expect(lintDoneProblem(repo: c, lint: book[repo: c]!.lint, comments: [TrelloComment(at: ago(1), text: local)]) == nil)
        // A repo without lint never blocks Done.
        #expect(lintDoneProblem(repo: a, lint: .missing, comments: []) == nil)
    }
}
