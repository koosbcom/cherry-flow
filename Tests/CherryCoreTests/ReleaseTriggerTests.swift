import Foundation
import Testing
@testable import CherryCore

// CF-412: a merged standalone card of a project with release on gets one release and one line. No network: every `gh`
// call goes to a fake, and the agent is a closure that answers from a script.

private let repo = "acme/garden-app"
private let prURL = URL(string: "https://github.com/acme/garden-app/pull/42")!
private let merge = "0123456789abcdef0123456789abcdef01234567"
private let older = "fedcba9876543210fedcba9876543210fedcba98"
private let feat = ReleaseCommit(sha: "b2c3d4e5f60718293a4b5c6d7e8f901234567890", subject: "feat: sounds for alerts", body: "")
private let since = ago(60) // the rule was turned on an hour before noon
private let rules = ProjectRulesBook(rules: ["Garden": ProjectRules(release: true, releaseSince: since)])
private let testLocks = FileManager.default.temporaryDirectory.appendingPathComponent("cherry-flow-release-trigger-tests")

private func ok(_ out: String = "") -> CommandResult { CommandResult(status: 0, out: out, err: "") }
private func fail(_ err: String) -> CommandResult { CommandResult(status: 1, out: "", err: err) }
private func iso(_ d: Date) -> String { ISO8601DateFormatter().string(from: d) }

/// GitHub for one repo: the PR's state, one earlier release and the commit `feat` since it.
private final class FakeGitHub: CommandRunner, @unchecked Sendable {
    var state = "MERGED"
    var mergedAt = ago(10)
    var tags: [(name: String, sha: String)] = [("v1.4.2", older)]
    var releases: Set<String> = ["v1.4.2"]
    private(set) var commands: [[String]] = []
    private let lock = NSLock()
    func run(_ args: [String], in dir: URL) -> CommandResult { lock.withLock { answer(args) } }
    private func answer(_ args: [String]) -> CommandResult {
        commands.append(args)
        if args.starts(with: ["gh", "pr", "view"]) {
            let merged = state == "MERGED"
            return ok(#"{"state":"\#(state)","mergeCommit":\#(merged ? #"{"oid":"\#(merge)"}"# : "null"),"mergedAt":\#(merged ? "\"\(iso(mergedAt))\"" : "null")}"#)
        }
        if args.starts(with: ["gh", "api", "repos/\(repo)/tags"]) { return ok(tags.map { "\($0.name) \($0.sha)\n" }.joined()) }
        if args.starts(with: ["gh", "api", "repos/\(repo)/releases/latest"]) {
            let last = tags.last { releases.contains($0.name) }?.name
            return last.map { ok(#"{"tag_name":"\#($0)"}"#) } ?? fail("gh: Not Found (HTTP 404)")
        }
        if args.count > 2, args[0...1] == ["gh", "api"], args[2].hasPrefix("repos/\(repo)/compare/") {
            let released = tags.contains { $0.sha == merge && releases.contains($0.name) }
            return ok(released ? #"[{"commits":[]}]"# : #"[{"commits":[{"sha":"\#(feat.sha)","commit":{"message":"\#(feat.subject)"}}]}]"#)
        }
        if args.starts(with: ["gh", "release", "create"]) {
            releases.insert(args[3]); tags.append((args[3], merge))
            return ok()
        }
        if args.starts(with: ["gh", "release", "view"]) {
            guard releases.contains(args[3]) else { return fail("release not found") }
            return ok(#"{"url":"https://github.com/\#(repo)/releases/tag/\#(args[3])"}"#)
        }
        return fail("unexpected: \(args.joined(separator: " "))")
    }
    var creates: [[String]] { lock.withLock { commands.filter { $0.starts(with: ["gh", "release", "create"]) } } }
}

/// The agent: answers each prompt in turn from `replies`, and counts the prompts.
private final class FakeAgent: @unchecked Sendable {
    var replies: [String]
    private(set) var prompts: [String] = []
    private let lock = NSLock()
    init(_ replies: [String]) { self.replies = replies }
    var ask: @Sendable (String) async throws -> String {
        { [self] prompt in lock.withLock { prompts.append(prompt); return replies.isEmpty ? "" : replies.removeFirst() } }
    }
}

private let goodReply = #"{"level":"minor","why":"Adds alert sounds.","commits":["b2c3d4e"]}"#

private func task(_ id: String = "c1", list: ListKind = .done, project: String = "Garden", repo: String? = repo, pr: URL? = prURL,
                  standalone: Bool = true) -> TaskItem {
    var t = TaskItem(id: id, shortLink: "s-\(id)", url: URL(string: "https://trello.com/c/s-\(id)")!, project: project, title: "A task",
                     topic: nil, list: list, phase: nil, status: "Done", running: false, stuck: nil, since: nil, lastActivity: nil, repo: repo, pr: pr)
    t.standalone = standalone
    return t
}

@Suite struct ReleaseTriggerTests {
    @Test("S3 merged standalone card with release on yields one Released line") func released() async throws {
        let jobs = dueStandaloneReleases(tasks: [task()], rules: rules, comments: [:])
        let job = try #require(jobs.first)
        #expect(jobs.count == 1)
        #expect(job == ReleaseJob(card: "c1", shortLink: "s-c1", project: "Garden", repo: repo, pr: prURL, releaseSince: since))
        let gh = FakeGitHub(), agent = FakeAgent([goodReply])
        let line = await runReleaseJob(job, runner: gh, ask: agent.ask, lockFolder: testLocks)
        #expect(line == "Released: \(repo)@v1.5.0 https://github.com/\(repo)/releases/tag/v1.5.0")
        #expect(gh.creates.count == 1)
        #expect(gh.commands.first == ["gh", "pr", "view", prURL.absoluteString, "--json", "state,mergeCommit,mergedAt"])
        #expect(agent.prompts.count == 1)
        #expect(agent.prompts.first == releaseLevelPrompt(repo: repo, previousTag: "v1.4.2", commits: [feat]))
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
        gh.mergedAt = ago(90) // merged half an hour before the rule was turned on
        let line = await runReleaseJob(job, runner: gh, ask: agent.ask, lockFolder: testLocks)
        #expect(line == nil)
        #expect(gh.creates.isEmpty)
        #expect(gh.commands.allSatisfy { $0.starts(with: ["gh", "pr", "view"]) })
        #expect(agent.prompts.isEmpty)
    }

    @Test("a PR not yet MERGED waits without a line and stays due") func notMerged() async throws {
        let job = try #require(dueStandaloneReleases(tasks: [task()], rules: rules, comments: [:]).first)
        let gh = FakeGitHub(), agent = FakeAgent([goodReply])
        gh.state = "OPEN"
        #expect(await runReleaseJob(job, runner: gh, ask: agent.ask, lockFolder: testLocks) == nil)
        #expect(gh.creates.isEmpty && agent.prompts.isEmpty)
        // Nothing was written, so the card is still due.
        #expect(dueStandaloneReleases(tasks: [task()], rules: rules, comments: [:]) == [job])
    }

    @Test("S3 nil then MERGED on the next refresh gives one release") func nilThenMerged() async throws {
        let gh = FakeGitHub(), agent = FakeAgent([goodReply])
        gh.state = "OPEN"
        var comments: [String: [TrelloComment]] = [:]
        var posted: [String] = []
        // Two refreshes, as the app runs them: each due job, its line (if any) commented on the card.
        func refresh() async {
            for job in dueStandaloneReleases(tasks: [task()], rules: rules, comments: comments) {
                if let line = await runReleaseJob(job, runner: gh, ask: agent.ask, lockFolder: testLocks) {
                    posted.append(line); comments[job.card, default: []].append(TrelloComment(at: noon, text: line))
                }
            }
        }
        await refresh()
        #expect(posted.isEmpty)
        gh.state = "MERGED"
        await refresh()
        await refresh() // a third refresh finds the line and does nothing
        #expect(posted == ["Released: \(repo)@v1.5.0 https://github.com/\(repo)/releases/tag/v1.5.0"])
        #expect(gh.creates.count == 1)
        #expect(agent.prompts.count == 1)
    }

    @Test("a merge from before the app opened, still uncommented, gives one Released line") func mergedWhileClosed() async throws {
        // Merged after releaseSince but before this launch: nothing is stored, so the first refresh finds it.
        let job = try #require(dueStandaloneReleases(tasks: [task()], rules: rules, comments: [:]).first)
        let gh = FakeGitHub(), agent = FakeAgent([goodReply])
        gh.mergedAt = ago(55)
        let line = await runReleaseJob(job, runner: gh, ask: agent.ask, lockFolder: testLocks)
        #expect(line == "Released: \(repo)@v1.5.0 https://github.com/\(repo)/releases/tag/v1.5.0")
        #expect(gh.creates.count == 1)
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
        #expect(line?.hasPrefix("Released: \(repo)@v1.5.0 ") == true)
        #expect(agent.prompts.count == 2)
    }

    @Test("a release already on the merge, its line lost, is found again without asking") func alreadyReleased() async throws {
        let job = try #require(dueStandaloneReleases(tasks: [task()], rules: rules, comments: [:]).first)
        let gh = FakeGitHub(), agent = FakeAgent([])
        gh.tags.append(("v1.5.0", merge)); gh.releases.insert("v1.5.0")
        let line = await runReleaseJob(job, runner: gh, ask: agent.ask, lockFolder: testLocks)
        #expect(line == "Released: \(repo)@v1.5.0 https://github.com/\(repo)/releases/tag/v1.5.0")
        #expect(gh.creates.isEmpty && agent.prompts.isEmpty)
    }

    @Test("every English sentence in ReleaseTrigger.swift and AppModel+ReleaseRule.swift is in ReleaseRule.txt with a reason") func machineRead() throws {
        for file in ["Sources/CherryCore/ReleaseTrigger.swift", "Sources/CherryFlow/AppModel+ReleaseRule.swift"] {
            let bare = untranslatedSentences(in: try sourceLines(file), allow: "ReleaseRule")
            #expect(bare.isEmpty, "\(file): \(bare)")
        }
    }
}
