import Foundation
import Testing
@testable import CherryCore

// CF-412: a merged standalone card of a project with release on gets one release and one line. No network: every `gh`
// call goes to a fake, and the agent is a closure that answers from a script.

private let repo = "acme/garden-app"
private let prURL = URL(string: "https://github.com/acme/garden-app/pull/42")!
private let pr2URL = URL(string: "https://github.com/acme/garden-app/pull/43")!
private let older = "fedcba9876543210fedcba9876543210fedcba98"
private let mid = ReleaseCommit(sha: "a1b2c3d4e5f60718293a4b5c6d7e8f9012345678", subject: "fix: the sidebar keeps its width", body: "")
private let feat = ReleaseCommit(sha: "b2c3d4e5f60718293a4b5c6d7e8f901234567890", subject: "feat: sounds for alerts", body: "")
private let feat2 = ReleaseCommit(sha: "c3d4e5f60718293a4b5c6d7e8f901234567890ab", subject: "feat: quiet hours", body: "")
private let since = ago(60) // the rule was turned on an hour before noon
private let rules = ProjectRulesBook(rules: ["Garden": ProjectRules(release: true, releaseSince: since)])
private let testLocks = FileManager.default.temporaryDirectory.appendingPathComponent("cherry-flow-release-trigger-tests")

private func ok(_ out: String = "") -> CommandResult { CommandResult(status: 0, out: out, err: "") }
private func fail(_ err: String) -> CommandResult { CommandResult(status: 1, out: "", err: err) }
private func iso(_ d: Date) -> String { ISO8601DateFormatter().string(from: d) }

/// GitHub for one repo with a straight history: `older` (released as v1.4.2), then `feat`, the merge of PR 42. Other
/// commits and PRs are added by the tests. The latest release is the last tag given a release.
private final class FakeGitHub: CommandRunner, @unchecked Sendable {
    var history: [ReleaseCommit] = [ReleaseCommit(sha: older, subject: "chore: start", body: ""), feat]
    var prs: [URL: (state: String, sha: String, at: Date)] = [prURL: ("MERGED", feat.sha, ago(10))]
    var tags: [(name: String, sha: String)] = [("v1.4.2", older)]
    var releases: [String] = ["v1.4.2"]
    var latestFails = false
    var viewFails = false
    /// Runs inside each `releases/latest` answer, with its count, to change the repo between two reads.
    var onLatest: (FakeGitHub, Int) -> Void = { _, _ in }
    private var latestReads = 0
    /// PRs whose `gh pr view` fails.
    var unreadable: Set<URL> = []
    private(set) var commands: [[String]] = []
    private let lock = NSLock()
    func run(_ args: [String], in dir: URL) -> CommandResult { lock.withLock { answer(args) } }
    func release(_ tag: String, on sha: String) { lock.withLock { tags.append((tag, sha)); releases.append(tag) } }
    private func answer(_ args: [String]) -> CommandResult {
        commands.append(args)
        if args.starts(with: ["gh", "pr", "view"]), unreadable.contains(URL(string: args[3])!) { return fail("gh: Server Error (HTTP 502)") }
        if args.starts(with: ["gh", "pr", "view"]), let pr = prs[URL(string: args[3])!] {
            let merged = pr.state == "MERGED"
            return ok(#"{"state":"\#(pr.state)","mergeCommit":\#(merged ? #"{"oid":"\#(pr.sha)"}"# : "null"),"mergedAt":\#(merged ? "\"\(iso(pr.at))\"" : "null")}"#)
        }
        if args.starts(with: ["gh", "api", "repos/\(repo)/tags"]) { return ok(tags.map { "\($0.name) \($0.sha)\n" }.joined()) }
        if args.starts(with: ["gh", "api", "repos/\(repo)/releases/latest"]) {
            if latestFails { return fail("gh: Server Error (HTTP 502)") }
            latestReads += 1
            onLatest(self, latestReads)
            return releases.last.map { ok(#"{"tag_name":"\#($0)"}"#) } ?? fail("gh: Not Found (HTTP 404)")
        }
        if args.count > 2, args[0...1] == ["gh", "api"], args[2].hasPrefix("repos/\(repo)/compare/") {
            let refs = args[2].dropFirst("repos/\(repo)/compare/".count).split(separator: "?")[0].components(separatedBy: "...")
            let baseSha = tags.first { $0.name == refs[0] }?.sha ?? refs[0]
            guard let b = history.firstIndex(where: { $0.sha == baseSha }), let h = history.firstIndex(where: { $0.sha == refs[1] }) else { return fail("no such ref") }
            let commits = h > b ? Array(history[(b + 1)...h]) : []
            let items = commits.map { #"{"sha":"\#($0.sha)","commit":{"message":"\#($0.subject)"}}"# }.joined(separator: ",")
            return ok(#"[{"commits":[\#(items)]}]"#)
        }
        if args.starts(with: ["gh", "release", "create"]) {
            let target = args[args.firstIndex(of: "--target")! + 1]
            tags.append((args[3], target)); releases.append(args[3])
            return ok()
        }
        if args.starts(with: ["gh", "release", "view"]) {
            if viewFails { return fail("gh: Server Error (HTTP 502)") }
            guard releases.contains(args[3]) else { return fail("release not found") }
            return ok(#"{"url":"https://github.com/\#(repo)/releases/tag/\#(args[3])"}"#)
        }
        return fail("unexpected: \(args.joined(separator: " "))")
    }
    var creates: [[String]] { lock.withLock { commands.filter { $0.starts(with: ["gh", "release", "create"]) } } }
}

/// The agent: answers each prompt in turn from `replies`, and counts the prompts. `onAsk` runs before each answer.
private final class FakeAgent: @unchecked Sendable {
    var replies: [String]
    var onAsk: (Int) -> Void = { _ in }
    private(set) var prompts: [String] = []
    private let lock = NSLock()
    init(_ replies: [String]) { self.replies = replies }
    var ask: @Sendable (String) async throws -> String {
        { [self] prompt in
            let n = lock.withLock { prompts.append(prompt); return prompts.count }
            onAsk(n)
            return lock.withLock { replies.isEmpty ? "" : replies.removeFirst() }
        }
    }
}

private func reply(_ commit: ReleaseCommit, _ level: String = "minor") -> String {
    #"{"level":"\#(level)","why":"Adds a feature.","commits":["\#(commit.sha.prefix(7))"]}"#
}
private let goodReply = reply(feat)
private func releasedLine(_ tag: String) -> String { "Released: \(repo)@\(tag) https://github.com/\(repo)/releases/tag/\(tag)" }

private func task(_ id: String = "c1", list: ListKind = .done, project: String = "Garden", repo: String? = repo, cardRepo: String? = repo,
                  pr: URL? = prURL, standalone: Bool = true, activity: Date? = noon) -> TaskItem {
    var t = TaskItem(id: id, shortLink: "s-\(id)", url: URL(string: "https://trello.com/c/s-\(id)")!, project: project, title: "A task",
                     topic: nil, list: list, phase: nil, status: "Done", running: false, stuck: nil, since: nil, lastActivity: nil, repo: repo, pr: pr)
    t.standalone = standalone; t.cardRepo = cardRepo; t.cardActivity = activity
    return t
}

/// One refresh as the app runs it: the jobs to run, oldest merge first, each line commented on its card.
private func refresh(_ tasks: [TaskItem], gh: FakeGitHub, agent: FakeAgent, comments: inout [String: [TrelloComment]]) async -> [String] {
    var posted: [String] = []
    let jobs = orderReleaseJobs(releaseJobsToRun(tasks: tasks, rules: rules, comments: comments, running: []), runner: gh).run
    for job in jobs {
        if let line = await runReleaseJob(job, runner: gh, ask: agent.ask, lockFolder: testLocks) {
            posted.append(line); comments[job.card, default: []].append(TrelloComment(at: noon, text: line))
        }
    }
    return posted
}

@Suite struct ReleaseTriggerTests {
    @Test("S3 merged standalone card with release on yields one Released line") func released() async throws {
        let jobs = dueStandaloneReleases(tasks: [task()], rules: rules, comments: [:])
        let job = try #require(jobs.first)
        #expect(jobs.count == 1)
        #expect(job == ReleaseJob(card: "c1", shortLink: "s-c1", project: "Garden", repo: repo, pr: prURL, releaseSince: since))
        let gh = FakeGitHub(), agent = FakeAgent([goodReply])
        let line = await runReleaseJob(job, runner: gh, ask: agent.ask, lockFolder: testLocks)
        #expect(line == releasedLine("v1.5.0"))
        #expect(gh.creates.count == 1)
        #expect(gh.commands.first == ["gh", "pr", "view", prURL.absoluteString, "--json", "state,mergeCommit,mergedAt"])
        #expect(agent.prompts == [releaseLevelPrompt(repo: repo, previousTag: "v1.4.2", commits: [feat])])
        // Commented on the card, it is no longer due: the attempt is spent.
        let after = dueStandaloneReleases(tasks: [task()], rules: rules, comments: ["c1": [TrelloComment(at: noon, text: try #require(line))]])
        #expect(after.isEmpty)
    }

    @Test("S3 card with a Topic, stage or promote is not standalone") func standalone() throws {
        #expect(isStandaloneCard(desc: "Repo: acme/garden-app\nDepends on: none\n\n## Goal\nFix it"))
        #expect(!isStandaloneCard(desc: "Topic: Alerts\nRepo: acme/garden-app"))
        #expect(!isStandaloneCard(desc: "Topic: Alerts\nStage: local\nRepo: acme/garden-app"))
        #expect(!isStandaloneCard(desc: "Type: build\nRepo: acme/garden-app\nPromote: feature/alerts"))
        // Through the board: the flag follows the card's text and a feature set by hand.
        let cards = [card("aaaa1111", "[Garden] Lone fix", desc: "Repo: \(repo)"),
                     card("bbbb2222", "[Garden] Alerts part", desc: "Topic: Alerts\nRepo: \(repo)"),
                     card("cccc3333", "[Garden] Alerts: local stage", desc: "Topic: Alerts\nStage: local\nRepo: \(repo)"),
                     card("dddd4444", "[Garden] Alerts: promote", desc: "Topic: Alerts\nPromote: feature/alerts\nRepo: \(repo)"),
                     card("eeee5555", "[Garden] Set by hand", desc: "Repo: \(repo)")]
        let snapshot = buildSnapshot(trello: [TrelloList(name: "Done", cards: cards)], dispatcher: DispatcherData(), t3: nil,
                                     features: ["id-eeee5555": "Alerts"], now: noon)
        let flags = Dictionary(uniqueKeysWithValues: snapshot.tasks.map { ($0.shortLink, $0.standalone) })
        #expect(flags == ["aaaa1111": true, "bbbb2222": false, "cccc3333": false, "dddd4444": false, "eeee5555": false])
        // Not standalone, not in Done, no PR, or a PR outside the card's repo: no job.
        let none = [task("a", standalone: false), task("b", list: .verifying), task("c", pr: nil),
                    task("d", pr: URL(string: "https://github.com/acme/other/pull/1")!)]
        #expect(dueStandaloneReleases(tasks: none, rules: rules, comments: [:]).isEmpty)
    }

    @Test("the card's Repo: line must match the PR even when the dispatcher names no repo") func repoLine() throws {
        let other = URL(string: "https://github.com/acme/other/pull/7")!
        #expect(dueStandaloneReleases(tasks: [task(repo: nil, pr: other)], rules: rules, comments: [:]).isEmpty)
        #expect(dueStandaloneReleases(tasks: [task(repo: nil, cardRepo: nil)], rules: rules, comments: [:]).isEmpty)
        #expect(dueStandaloneReleases(tasks: [task(repo: repo, cardRepo: "acme/other")], rules: rules, comments: [:]).isEmpty)
        #expect(dueStandaloneReleases(tasks: [task(repo: nil)], rules: rules, comments: [:]).map(\.repo) == [repo])
    }

    @Test("rule off or merge before releaseSince does nothing") func ruleOffOrOld() async throws {
        let off = ProjectRulesBook(rules: ["Garden": ProjectRules(release: false, text: "commit in English")])
        #expect(dueStandaloneReleases(tasks: [task()], rules: off, comments: [:]).isEmpty)
        #expect(dueStandaloneReleases(tasks: [task(project: "Elsewhere")], rules: rules, comments: [:]).isEmpty)
        // A Not released line for the repo also spends the attempt; one for another repo does not.
        let notReleased = TrelloComment(at: noon, text: "Not released: \(repo): the agent's level could not be read")
        #expect(dueStandaloneReleases(tasks: [task()], rules: rules, comments: ["c1": [notReleased]]).isEmpty)
        let other = TrelloComment(at: noon, text: "Released: acme/other@v2.0.0 https://github.com/acme/other/releases/tag/v2.0.0")
        #expect(dueStandaloneReleases(tasks: [task()], rules: rules, comments: ["c1": [other]]).count == 1)

        let job = try #require(dueStandaloneReleases(tasks: [task()], rules: rules, comments: [:]).first)
        let gh = FakeGitHub(), agent = FakeAgent([goodReply])
        gh.prs[prURL]?.at = ago(90) // merged half an hour before the rule was turned on
        let line = await runReleaseJob(job, runner: gh, ask: agent.ask, lockFolder: testLocks)
        #expect(line == nil)
        #expect(gh.creates.isEmpty)
        #expect(gh.commands.allSatisfy { $0.starts(with: ["gh", "pr", "view"]) })
        #expect(agent.prompts.isEmpty)
        #expect(orderReleaseJobs([job], runner: gh) == ReleaseOrder(mergedBefore: [job]))
    }

    @Test("a card moved to Done before the rule was on, whose PR merged after it, gets its release") func doneBeforeMergedAfter() async throws {
        // The card went to Done with its PR queued; the queue merged it once the rule was on. GitHub's mergedAt decides.
        let job = try #require(dueStandaloneReleases(tasks: [task(activity: ago(90))], rules: rules, comments: [:]).first)
        let gh = FakeGitHub(), agent = FakeAgent([goodReply])
        gh.prs[prURL]?.at = ago(30)
        #expect(orderReleaseJobs([job], runner: gh).run == [job])
        #expect(await runReleaseJob(job, runner: gh, ask: agent.ask, lockFolder: testLocks) == releasedLine("v1.5.0"))
    }

    @Test("a PR not yet MERGED waits without a line and stays due") func notMerged() async throws {
        let job = try #require(dueStandaloneReleases(tasks: [task()], rules: rules, comments: [:]).first)
        let gh = FakeGitHub(), agent = FakeAgent([goodReply])
        gh.prs[prURL]?.state = "OPEN"
        #expect(await runReleaseJob(job, runner: gh, ask: agent.ask, lockFolder: testLocks) == nil)
        #expect(gh.creates.isEmpty && agent.prompts.isEmpty)
        #expect(orderReleaseJobs([job], runner: gh) == ReleaseOrder(waiting: [job]))
        // Nothing was written, so the card is still due, and the app's next refresh runs it again.
        #expect(releaseJobsToRun(tasks: [task()], rules: rules, comments: [:], running: []) == [job])
        #expect(releaseJobsToRun(tasks: [task()], rules: rules, comments: [:], running: ["c1"]).isEmpty)
    }

    @Test("S3 nil then MERGED on the next refresh gives one release") func nilThenMerged() async throws {
        let gh = FakeGitHub(), agent = FakeAgent([goodReply])
        gh.prs[prURL]?.state = "OPEN"
        var comments: [String: [TrelloComment]] = [:]
        #expect(await refresh([task()], gh: gh, agent: agent, comments: &comments).isEmpty)
        gh.prs[prURL]?.state = "MERGED"
        #expect(await refresh([task()], gh: gh, agent: agent, comments: &comments) == [releasedLine("v1.5.0")])
        #expect(await refresh([task()], gh: gh, agent: agent, comments: &comments).isEmpty) // the line is there now
        #expect(gh.creates.count == 1)
        #expect(agent.prompts.count == 1)
    }

    @Test("a merge from before the app opened, still uncommented, gives one Released line") func mergedWhileClosed() async throws {
        // Merged after releaseSince but before this launch: nothing is stored, so the first refresh finds it.
        let job = try #require(dueStandaloneReleases(tasks: [task()], rules: rules, comments: [:]).first)
        let gh = FakeGitHub(), agent = FakeAgent([goodReply])
        gh.prs[prURL]?.at = ago(55)
        #expect(await runReleaseJob(job, runner: gh, ask: agent.ask, lockFolder: testLocks) == releasedLine("v1.5.0"))
        #expect(gh.creates.count == 1)
    }

    @Test("a card in Done for over seven days is still a release candidate after a reopen") func oldDoneCard() async throws {
        // The rule was on for twelve days; the card was merged and moved to Done ten days ago, when the app was closed.
        let longRules = ProjectRulesBook(rules: ["Garden": ProjectRules(release: true, releaseSince: ago(12 * 1440))])
        let state = CardState(shortLink: "ffff6666", repo: repo, phase: .done, phaseAt: ago(10 * 1440), doneAt: ago(10 * 1440), pr: prURL)
        let old = card("ffff6666", "[Garden] Old fix", desc: "Repo: \(repo)", active: ago(10 * 1440))
        let snapshot = buildSnapshot(trello: [TrelloList(name: "Done", cards: [old])], dispatcher: DispatcherData(cards: ["id-ffff6666": state]), t3: nil, now: noon)
        #expect(snapshot.tasks.isEmpty) // the board still hides it
        let jobs = releaseJobsToRun(tasks: snapshot.releaseCandidates, rules: longRules, comments: [:], running: [])
        let job = try #require(jobs.first)
        #expect(jobs.count == 1 && job.card == "id-ffff6666")
        let gh = FakeGitHub(), agent = FakeAgent([goodReply])
        gh.prs[prURL]?.at = ago(10 * 1440)
        #expect(await runReleaseJob(job, runner: gh, ask: agent.ask, lockFolder: testLocks) == releasedLine("v1.5.0"))
    }

    @Test("two merges made while the app was closed are released oldest first, whatever the board order") func oldestFirst() async throws {
        let gh = FakeGitHub(), agent = FakeAgent([reply(feat), reply(feat2)])
        gh.history.append(feat2)
        gh.prs[pr2URL] = ("MERGED", feat2.sha, ago(5)) // PR 43 merged after PR 42
        var comments: [String: [TrelloComment]] = [:]
        // The newer card sits on top of Done.
        let posted = await refresh([task("c2", pr: pr2URL), task("c1")], gh: gh, agent: agent, comments: &comments)
        #expect(posted == [releasedLine("v1.5.0"), releasedLine("v1.6.0")])
        #expect(comments["c1"]?.map(\.text) == [releasedLine("v1.5.0")])
        #expect(comments["c2"]?.map(\.text) == [releasedLine("v1.6.0")])
        #expect(agent.prompts == [releaseLevelPrompt(repo: repo, previousTag: "v1.4.2", commits: [feat]),
                                  releaseLevelPrompt(repo: repo, previousTag: "v1.5.0", commits: [feat2])])
    }

    @Test("a repo with a PR that cannot be read releases nothing until the order of its merges is known") func unreadableOrder() async throws {
        let gh = FakeGitHub(), agent = FakeAgent([reply(feat), reply(feat2)])
        gh.history.append(feat2)
        gh.prs[pr2URL] = ("MERGED", feat2.sha, ago(5))
        gh.unreadable = [prURL] // the older PR cannot be read this time
        var comments: [String: [TrelloComment]] = [:]
        let tasks = [task("c2", pr: pr2URL), task("c1")]
        let order = orderReleaseJobs(releaseJobsToRun(tasks: tasks, rules: rules, comments: comments, running: []), runner: gh)
        #expect(order.run.isEmpty && order.deferredRepos == [repo])
        #expect(await refresh(tasks, gh: gh, agent: agent, comments: &comments).isEmpty)
        #expect(gh.creates.isEmpty)
        gh.unreadable = []
        #expect(await refresh(tasks, gh: gh, agent: agent, comments: &comments) == [releasedLine("v1.5.0"), releasedLine("v1.6.0")])
    }

    @Test("a release that the publisher sees but the agent did not sends the job back to the agent") func publisherRangeMoved() async throws {
        let gh = FakeGitHub(), agent = FakeAgent([#"{"level":"major","why":"Two changes that break the old settings file.","commits":["a1b2c3d","b2c3d4e"]}"#, goodReply])
        gh.history.insert(mid, at: 1)
        // Reads 1 and 2 are the read-only pass and the prompt's tag; read 3 is the publisher's own, after the agent answered.
        gh.onLatest = { g, n in if n == 3 { g.tags.append(("v1.4.3", mid.sha)); g.releases.append("v1.4.3") } }
        let job = try #require(dueStandaloneReleases(tasks: [task()], rules: rules, comments: [:]).first)
        let line = await runReleaseJob(job, runner: gh, ask: agent.ask, lockFolder: testLocks)
        #expect(line == releasedLine("v1.5.0"))
        #expect(agent.prompts.count == 2)
        #expect(agent.prompts.last == releaseLevelPrompt(repo: repo, previousTag: "v1.4.3", commits: [feat]))
        let create = try #require(gh.creates.first)
        #expect(gh.creates.count == 1)
        #expect(!create[create.firstIndex(of: "--notes")! + 1].contains("a1b2c3d"))
    }

    @Test("a release that comes out while the agent answers makes the job ask again about the new range") func rangeMoved() async throws {
        let gh = FakeGitHub(), agent = FakeAgent([#"{"level":"minor","why":"Two changes.","commits":["a1b2c3d","b2c3d4e"]}"#, goodReply])
        gh.history.insert(mid, at: 1)
        agent.onAsk = { n in if n == 1 { gh.release("v1.4.3", on: mid.sha) } }
        let job = try #require(dueStandaloneReleases(tasks: [task()], rules: rules, comments: [:]).first)
        let line = await runReleaseJob(job, runner: gh, ask: agent.ask, lockFolder: testLocks)
        #expect(line == releasedLine("v1.5.0"))
        #expect(agent.prompts == [releaseLevelPrompt(repo: repo, previousTag: "v1.4.2", commits: [mid, feat]),
                                  releaseLevelPrompt(repo: repo, previousTag: "v1.4.3", commits: [feat])])
        let create = try #require(gh.creates.first)
        let notes = create[create.firstIndex(of: "--notes")! + 1]
        #expect(!notes.contains("a1b2c3d") && notes.contains("b2c3d4e"))
    }

    @Test("a card or rule that changed while the agent answered publishes nothing and writes no line") func noLongerDue() async throws {
        let job = try #require(dueStandaloneReleases(tasks: [task()], rules: rules, comments: [:]).first)
        let gh = FakeGitHub(), agent = FakeAgent([goodReply])
        let line = await runReleaseJob(job, runner: gh, ask: agent.ask, stillDue: { false }, lockFolder: testLocks)
        #expect(line == nil)
        #expect(gh.creates.isEmpty)
    }

    @Test("a gh read that fails before publishing writes no line") func readFails() async throws {
        let job = try #require(dueStandaloneReleases(tasks: [task()], rules: rules, comments: [:]).first)
        let gh = FakeGitHub(), agent = FakeAgent([goodReply])
        gh.latestFails = true
        #expect(await runReleaseJob(job, runner: gh, ask: agent.ask, lockFolder: testLocks) == nil)
        #expect(gh.creates.isEmpty && agent.prompts.isEmpty)
    }

    @Test("unreadable agent reply twice gives a Not released line, no release") func unreadableTwice() async throws {
        let job = try #require(dueStandaloneReleases(tasks: [task()], rules: rules, comments: [:]).first)
        let gh = FakeGitHub(), agent = FakeAgent(["sure, minor", #"{"level":"huge","why":"x","commits":["b2c3d4e"]}"#])
        let line = await runReleaseJob(job, runner: gh, ask: agent.ask, lockFolder: testLocks)
        #expect(line == "Not released: \(repo): the agent's level could not be read")
        #expect(gh.creates.isEmpty)
        #expect(agent.prompts.count == 2)
        #expect(agent.prompts.last?.hasPrefix("Cherry Flow could not read your last reply:") == true)
    }

    @Test("an unreadable reply then a good one releases") func retryThenGood() async throws {
        let job = try #require(dueStandaloneReleases(tasks: [task()], rules: rules, comments: [:]).first)
        let gh = FakeGitHub(), agent = FakeAgent(["sure, minor", "=== REPLY ===\n\(goodReply)\n=== END ==="])
        let line = await runReleaseJob(job, runner: gh, ask: agent.ask, lockFolder: testLocks)
        #expect(line == releasedLine("v1.5.0"))
        #expect(agent.prompts.count == 2)
    }

    @Test("a release already on the merge, its line lost, is found again without asking") func alreadyReleased() async throws {
        let job = try #require(dueStandaloneReleases(tasks: [task()], rules: rules, comments: [:]).first)
        let gh = FakeGitHub(), agent = FakeAgent([])
        gh.release("v1.5.0", on: feat.sha)
        gh.latestFails = true // the latest release is never read: the tag on the merge answers first
        #expect(await runReleaseJob(job, runner: gh, ask: agent.ask, lockFolder: testLocks) == releasedLine("v1.5.0"))
        #expect(gh.creates.isEmpty && agent.prompts.isEmpty)
    }

    @Test("a release on the merge whose url cannot be read now leaves the card due") func recoveryReadFails() async throws {
        let job = try #require(dueStandaloneReleases(tasks: [task()], rules: rules, comments: [:]).first)
        let gh = FakeGitHub(), agent = FakeAgent([])
        gh.release("v1.5.0", on: feat.sha)
        gh.viewFails = true
        #expect(await runReleaseJob(job, runner: gh, ask: agent.ask, lockFolder: testLocks) == nil)
        #expect(gh.creates.isEmpty && agent.prompts.isEmpty)
        gh.viewFails = false
        #expect(await runReleaseJob(job, runner: gh, ask: agent.ask, lockFolder: testLocks) == releasedLine("v1.5.0"))
    }

    @Test("finding a release on the merge never creates one, and a gone release goes through the agent") func recoveryNeverCreates() async throws {
        let job = try #require(dueStandaloneReleases(tasks: [task()], rules: rules, comments: [:]).first)
        // A tag on the merge whose release is gone: D11's stop, with nothing created and the agent not asked.
        let gh = FakeGitHub(), agent = FakeAgent([goodReply])
        gh.tags.append(("v1.5.0", feat.sha))
        let line = await runReleaseJob(job, runner: gh, ask: agent.ask, stillDue: { false }, lockFolder: testLocks)
        #expect(line == "Not released: \(repo): tag v1.5.0 already on \(feat.sha) without a release")
        #expect(gh.creates.isEmpty && agent.prompts.isEmpty)
        // Tag and release both gone: the normal flow, which asks the agent and here stops at stillDue.
        gh.tags.removeLast()
        #expect(await runReleaseJob(job, runner: gh, ask: agent.ask, stillDue: { false }, lockFolder: testLocks) == nil)
        #expect(gh.creates.isEmpty && agent.prompts.count == 1)
    }

    @Test("every English sentence in ReleaseTrigger.swift and AppModel+ReleaseRule.swift is in ReleaseRule.txt with a reason") func machineRead() throws {
        for file in ["Sources/CherryCore/ReleaseTrigger.swift", "Sources/CherryFlow/AppModel+ReleaseRule.swift"] {
            let bare = untranslatedSentences(in: try sourceLines(file), allow: "ReleaseRule")
            #expect(bare.isEmpty, "\(file): \(bare)")
        }
    }
}
