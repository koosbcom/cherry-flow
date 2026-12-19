import Foundation
import Testing
@testable import CherryCore

// CF-463: every PR merged into a repo's base after `releaseSince` is due a release, whatever card (or none) it came from.
// CF-467: each job is published by the local `gh`, once, with Latest only on the newest merge.

private final class FakeRunner: CommandRunner, @unchecked Sendable {
    var rules: [([String], CommandResult)]
    var commands: [[String]] = []
    init(_ rules: [([String], CommandResult)]) { self.rules = rules }
    func run(_ args: [String], in dir: URL) -> CommandResult {
        commands.append(args)
        return rules.first { args.starts(with: $0.0) }?.1 ?? CommandResult(status: 1, out: "", err: "no rule")
    }
    func ran(_ prefix: [String]) -> Bool { commands.contains { $0.starts(with: prefix) } }
}
private func ok(_ out: String) -> CommandResult { CommandResult(status: 0, out: out, err: "") }

private let shaA = String(repeating: "a", count: 40)
private let shaB = String(repeating: "b", count: 40)
private let since = ago(60)
private func isoText(_ d: Date) -> String { ISO8601DateFormatter().string(from: d) }

private func pr(_ n: Int, _ sha: String, _ at: Date, title: String = "A change") -> String {
    #"{"number":\#(n),"title":"\#(title)","body":"","mergeCommit":{"oid":"\#(sha)"},"mergedAt":"\#(isoText(at))"}"#
}
private func list(_ prs: String...) -> CommandResult { ok("[" + prs.joined(separator: ",") + "]") }
private let rulesOn = ProjectRulesBook(rules: ["Garden": ProjectRules(release: true, releaseSince: since)])
private let gardenRepos = ["Garden": [ReleaseRepo(repo: "acme/garden-app", base: "main")]]
private let prList = ["gh", "pr", "list", "--repo", "acme/garden-app", "--base", "main", "--state", "merged"]
private let noReleases: ([String], CommandResult) = (["gh", "release", "list"], ok("[]"))

@Suite struct ReleaseMergesTests {
    @Test("S2 a delivery task's PR merged into the base after releaseSince makes one job with the merge sha")
    func deliveryTaskMergedAfter() {
        // The delivery was already under way when the rule was turned on; its task PR merged after that.
        let r = FakeRunner([(prList, list(pr(7, shaA, ago(10), title: "Delivery task: add the planter"))), noReleases])
        var ledger = ReleaseMergeLedger()
        let jobs = dueMergeReleases(rules: rulesOn, repos: gardenRepos, ledger: &ledger, runner: r)
        #expect(jobs.map(\.mergeSha) == [shaA])
        #expect(jobs.first?.repo == "acme/garden-app")
        #expect(jobs.first?.number == 7)
        #expect(jobs.first?.project == "Garden")
        let search = r.commands.first { $0.starts(with: prList) } ?? []
        #expect(search.contains("merged:>=\(isoText(since))"))
        #expect(search.contains("number,title,body,mergeCommit,mergedAt"))
    }

    @Test("S2 a PR merged before releaseSince makes no job")
    func mergedBefore() {
        let r = FakeRunner([(prList, list(pr(3, shaA, ago(90)))), noReleases])
        var ledger = ReleaseMergeLedger()
        #expect(dueMergeReleases(rules: rulesOn, repos: gardenRepos, ledger: &ledger, runner: r).isEmpty)
    }

    @Test("S2 a sha already in the ledger makes no job")
    func shaInLedger() {
        let r = FakeRunner([(prList, list(pr(7, shaA, ago(10)))), noReleases])
        var ledger = ReleaseMergeLedger()
        ledger.record(repo: "Acme/Garden-App", sha: shaA, value: "v1.0.0")
        #expect(dueMergeReleases(rules: rulesOn, repos: gardenRepos, ledger: &ledger, runner: r).isEmpty)
    }

    @Test("S2 a release whose targetCommitish is the sha makes no job and goes into the ledger")
    func releaseOnSha() {
        let r = FakeRunner([(prList, list(pr(7, shaA, ago(10)), pr(8, shaB, ago(5)))),
                            (["gh", "release", "list"], ok(#"[{"tagName":"v1.1.0"},{"tagName":"v1.0.0"}]"#)),
                            (["gh", "release", "view", "v1.1.0"], ok(#"{"targetCommitish":"main"}"#)),
                            (["gh", "api", "repos/acme/garden-app/commits/v1.1.0"], ok(String(repeating: "c", count: 40))),
                            (["gh", "release", "view", "v1.0.0"], ok(#"{"targetCommitish":"\#(shaA)"}"#))])
        var ledger = ReleaseMergeLedger()
        let jobs = dueMergeReleases(rules: rulesOn, repos: gardenRepos, ledger: &ledger, runner: r)
        #expect(jobs.map(\.mergeSha) == [shaB])
        #expect(ledger.value(repo: "acme/garden-app", sha: shaA) == "v1.0.0")
        #expect(ledger.entries["acme/garden-app@\(shaA)"] == "v1.0.0")
    }

    @Test("S2 a release made from the branch whose tag sits on the merge sha makes no job and goes into the ledger")
    func releaseFromBranchOnSha() {
        let r = FakeRunner([(prList, list(pr(7, shaA, ago(10)))),
                            (["gh", "release", "list"], ok(#"[{"tagName":"v1.1.0"}]"#)),
                            (["gh", "release", "view", "v1.1.0"], ok(#"{"targetCommitish":"main"}"#)),
                            (["gh", "api", "repos/acme/garden-app/commits/v1.1.0"], ok(shaA + "\n"))])
        var ledger = ReleaseMergeLedger()
        #expect(dueMergeReleases(rules: rulesOn, repos: gardenRepos, ledger: &ledger, runner: r).isEmpty)
        #expect(ledger.value(repo: "acme/garden-app", sha: shaA) == "v1.1.0")
    }

    @Test("S2 two PRs with one merge sha make one job")
    func oneJobPerSha() {
        let r = FakeRunner([(prList, list(pr(7, shaA, ago(10)), pr(8, shaA, ago(10)))), noReleases])
        var ledger = ReleaseMergeLedger()
        #expect(dueMergeReleases(rules: rulesOn, repos: gardenRepos, ledger: &ledger, runner: r).map(\.key) == ["acme/garden-app@\(shaA)"])
    }

    @Test("S2 a repo in two projects is read with each project's releaseSince")
    func repoInTwoProjects() {
        // Apple turned release on after the merge, Garden before it: Garden's rule still makes the job, once.
        let late = ago(5)
        let rules = ProjectRulesBook(rules: ["Apple": ProjectRules(release: true, releaseSince: late), "Garden": ProjectRules(release: true, releaseSince: since)])
        let lateList = ["gh", "pr", "list", "--repo", "acme/garden-app", "--base", "main", "--state", "merged", "--search", "merged:>=\(isoText(late))"]
        let r = FakeRunner([(lateList, list()), (prList, list(pr(7, shaA, ago(10)))), noReleases])
        var ledger = ReleaseMergeLedger()
        let repos = ["Apple": [ReleaseRepo(repo: "Acme/Garden-App", base: "main")], "Garden": [ReleaseRepo(repo: "acme/garden-app", base: "main")]]
        let jobs = dueMergeReleases(rules: rules, repos: repos, ledger: &ledger, runner: r)
        #expect(jobs.map(\.mergeSha) == [shaA])
        #expect(jobs.first?.project == "Garden")
    }

    @Test("S2 a project with release off runs no gh")
    func releaseOff() {
        let r = FakeRunner([(prList, list(pr(7, shaA, ago(10)))), noReleases])
        var ledger = ReleaseMergeLedger()
        let off = ProjectRulesBook(rules: ["Garden": ProjectRules(release: false, text: "Keep it short.")])
        #expect(dueMergeReleases(rules: off, repos: gardenRepos, ledger: &ledger, runner: r).isEmpty)
        #expect(dueMergeReleases(rules: ProjectRulesBook(), repos: gardenRepos, ledger: &ledger, runner: r).isEmpty)
        #expect(r.commands.isEmpty)
    }

    @Test("S2 a direct push to the base, with no PR, makes no job")
    func directPush() {
        // The base moved by a push; GitHub's list of merged PRs does not hold that commit.
        let r = FakeRunner([(prList, list()), noReleases])
        var ledger = ReleaseMergeLedger()
        #expect(dueMergeReleases(rules: rulesOn, repos: gardenRepos, ledger: &ledger, runner: r).isEmpty)
    }

    @Test("S2 only merges into the base count: the base comes from AddedRepo or the default branch")
    func onlyTheBase() {
        // A single-PR delivery's branch is not the base: only `--base <base>` is asked.
        let r = FakeRunner([(["gh", "repo", "view", "acme/garden-api"], ok(#"{"defaultBranchRef":{"name":"trunk"}}"#)),
                            (["gh", "pr", "list", "--repo", "acme/garden-api", "--base", "trunk"], list(pr(2, shaB, ago(20)))),
                            (prList, list(pr(1, shaA, ago(30)))), noReleases])
        var ledger = ReleaseMergeLedger()
        let repos = ["Garden": [ReleaseRepo(repo: "acme/garden-app", base: "main"), ReleaseRepo(repo: "acme/garden-api", base: nil)]]
        let jobs = dueMergeReleases(rules: rulesOn, repos: repos, ledger: &ledger, runner: r)
        #expect(jobs.map(\.mergeSha) == [shaA, shaB])  // oldest merge first, across repos
        let bases = r.commands.filter { $0.starts(with: ["gh", "pr", "list"]) }.compactMap { c in c.firstIndex(of: "--base").map { c[$0 + 1] } }
        #expect(Set(bases) == ["main", "trunk"])
        #expect(!r.ran(["gh", "repo", "view", "acme/garden-app"]))
    }

    @Test("S2 a repo whose releases cannot be read makes no job yet")
    func releasesUnreadable() {
        let r = FakeRunner([(prList, list(pr(7, shaA, ago(10))))])
        var ledger = ReleaseMergeLedger()
        #expect(dueMergeReleases(rules: rulesOn, repos: gardenRepos, ledger: &ledger, runner: r).isEmpty)
    }

    @Test("S2 the ledger reads a missing file as empty and keeps what it saves")
    func ledgerFile() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ledger-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("release-merges.json")
        #expect(ReleaseMergeLedger.load(url: url).entries.isEmpty)
        var ledger = ReleaseMergeLedger()
        ledger.record(repo: "Acme/Garden-App", sha: shaA, value: "not released: no commits")
        try ledger.save(url: url)
        #expect(ReleaseMergeLedger.load(url: url).value(repo: "acme/garden-app", sha: shaA) == "not released: no commits")
        try Data("not json".utf8).write(to: url)
        #expect(ReleaseMergeLedger.load(url: url).entries.isEmpty)
        #expect(releaseMergesURL(home: URL(fileURLWithPath: "/h")).path == "/h/Library/Application Support/Cherry Flow/release-merges.json")
    }

    // MARK: - CF-467: publishing the jobs

    @Test("S2 one job makes exactly one gh release create on its merge sha; a second pass with the ledger makes none")
    func oneJobOneRelease() async throws {
        let gh = MergeGitHub()
        gh.merge(7, shaA, ago(10))
        var ledger = ReleaseMergeLedger()
        let jobs = dueMergeReleases(rules: rulesOn, repos: gardenRepos, ledger: &ledger, runner: gh)
        let job = try #require(jobs.first)
        #expect(jobs.count == 1)
        let value = await publishMergeRelease(job: job, isNewest: mergeReleaseIsNewest(job, in: jobs), runner: gh, ask: agentCiting(shaA),
                                              sleep: { _ in }, ledger: &ledger, lockFolder: mergeLocks)
        #expect(value == "v1.1.0")
        #expect(gh.creates.count == 1)
        let create = try #require(gh.creates.first)
        #expect(create.starts(with: ["gh", "release", "create", "v1.1.0", "--repo", "acme/garden-app", "--target", shaA]))
        #expect(!create.contains { $0.hasPrefix("--latest") })
        #expect(ledger.value(repo: "acme/garden-app", sha: shaA) == "v1.1.0")
        // The next refresh reads the ledger: no job, no second create.
        #expect(dueMergeReleases(rules: rulesOn, repos: gardenRepos, ledger: &ledger, runner: gh).isEmpty)
        #expect(gh.creates.count == 1)
    }

    @Test("S2 two jobs in one batch: only the newest merge goes without --latest=false")
    func onlyNewestIsLatest() async throws {
        let gh = MergeGitHub()
        gh.merge(7, shaA, ago(20))
        gh.merge(8, shaB, ago(10))
        var ledger = ReleaseMergeLedger()
        let jobs = dueMergeReleases(rules: rulesOn, repos: gardenRepos, ledger: &ledger, runner: gh)
        #expect(jobs.map(\.mergeSha) == [shaA, shaB])
        #expect(jobs.map { mergeReleaseIsNewest($0, in: jobs) } == [false, true])
        for job in jobs {
            _ = await publishMergeRelease(job: job, isNewest: mergeReleaseIsNewest(job, in: jobs), runner: gh, ask: agentCiting(job.mergeSha),
                                          sleep: { _ in }, ledger: &ledger, lockFolder: mergeLocks)
        }
        #expect(gh.creates.count == 2)
        #expect(gh.creates.first?.contains("--latest=false") == true)
        #expect(gh.creates.first?.contains(shaA) == true)
        #expect(gh.creates.last?.contains { $0.hasPrefix("--latest") } == false)
        #expect(gh.creates.last?.contains(shaB) == true)
    }

    @Test("S2 a batch of merges older than the newest one the ledger records as released never becomes Latest")
    func reprocessedNeverLatest() async throws {
        let shaC = String(repeating: "c", count: 40)
        let gh = MergeGitHub()
        gh.merge(7, shaA, ago(20))
        gh.merge(8, shaB, ago(15))
        gh.merge(9, shaC, ago(5))
        var ledger = ReleaseMergeLedger()
        ledger.record(repo: "acme/garden-app", sha: shaC, value: "v1.4.0") // released earlier, by a card job or a merge job
        let jobs = dueMergeReleases(rules: rulesOn, repos: gardenRepos, ledger: &ledger, runner: gh)
        #expect(jobs.map(\.mergeSha) == [shaA, shaB])
        #expect(jobs.map { mergeReleaseIsNewest($0, in: jobs) } == [false, false])
        for job in jobs {
            _ = await publishMergeRelease(job: job, isNewest: mergeReleaseIsNewest(job, in: jobs), runner: gh, ask: agentCiting(job.mergeSha),
                                          sleep: { _ in }, ledger: &ledger, lockFolder: mergeLocks)
        }
        #expect(gh.creates.count == 2)
        #expect(gh.creates.allSatisfy { $0.contains("--latest=false") })
    }

    @Test("S2 a 429 on create waits and tries again")
    func rateLimitedThenReleased() async throws {
        let gh = MergeGitHub()
        gh.merge(7, shaA, ago(10))
        gh.createFailures = ["HTTP 429: API rate limit exceeded"]
        var ledger = ReleaseMergeLedger()
        let job = try #require(dueMergeReleases(rules: rulesOn, repos: gardenRepos, ledger: &ledger, runner: gh).first)
        let waits = Waits()
        let value = await publishMergeRelease(job: job, isNewest: true, runner: gh, ask: agentCiting(shaA), sleep: waits.sleep,
                                              ledger: &ledger, lockFolder: mergeLocks)
        #expect(waits.seconds == [1])
        #expect(gh.creates.count == 2)
        #expect(value == "v1.1.0")
        #expect(ledger.value(repo: "acme/garden-app", sha: shaA) == "v1.1.0")
    }

    @Test("S2 a 403 or 429 that keeps failing after the waits of 1 s, 2 s and 4 s goes into the ledger as not released")
    func rateLimitedThreeTimes() async throws {
        let gh = MergeGitHub()
        gh.merge(7, shaA, ago(10))
        gh.createFailures = ["HTTP 429: API rate limit exceeded", "HTTP 403: secondary rate limit", "HTTP 429: API rate limit exceeded",
                             "HTTP 429: API rate limit exceeded"]
        var ledger = ReleaseMergeLedger()
        let job = try #require(dueMergeReleases(rules: rulesOn, repos: gardenRepos, ledger: &ledger, runner: gh).first)
        let waits = Waits()
        let value = await publishMergeRelease(job: job, isNewest: true, runner: gh, ask: agentCiting(shaA), sleep: waits.sleep,
                                              ledger: &ledger, lockFolder: mergeLocks)
        #expect(waits.seconds == [1, 2, 4])
        #expect(gh.creates.count == 4)
        let stored = try #require(ledger.value(repo: "acme/garden-app", sha: shaA))
        #expect(stored.hasPrefix("not released: "))
        #expect(value == stored)
        // Settled: the next pass makes no job.
        #expect(dueMergeReleases(rules: rulesOn, repos: gardenRepos, ledger: &ledger, runner: gh).isEmpty)
    }

    @Test("S2 the agent gets the PR's title and body, not a card")
    func agentReadsThePR() async throws {
        let gh = MergeGitHub()
        gh.merge(7, shaA, ago(10), title: "Add the planter", body: "Planters hold three pots.")
        var ledger = ReleaseMergeLedger()
        let job = try #require(dueMergeReleases(rules: rulesOn, repos: gardenRepos, ledger: &ledger, runner: gh).first)
        let prompts = Prompts()
        _ = await publishMergeRelease(job: job, isNewest: true, runner: gh, ask: prompts.ask(replyCiting(shaA)), sleep: { _ in },
                                      ledger: &ledger, lockFolder: mergeLocks)
        let prompt = try #require(prompts.all.first)
        #expect(prompt.contains("#7"))
        #expect(prompt.contains("Add the planter"))
        #expect(prompt.contains("Planters hold three pots."))
        #expect(prompt.contains(releaseLevelPrompt(repo: "acme/garden-app", previousTag: "v1.0.0", commits: [gh.commit(shaA)])))
        #expect(!prompt.contains("trello"))
    }

    @Test("S2 a release published by a card job records its sha, and dueMergeReleases does not return that merge")
    func cardJobRecordsTheSha() async throws {
        let gh = MergeGitHub()
        let prURL = URL(string: "https://github.com/acme/garden-app/pull/7")!
        gh.merge(7, shaA, ago(10))
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ledger-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("release-merges.json")
        let job = ReleaseJob(card: "c1", shortLink: "s-c1", project: "Garden", repo: "acme/garden-app", pr: prURL, releaseSince: since)
        let line = await runReleaseJob(job, runner: gh, ask: agentCiting(shaA), lockFolder: mergeLocks, ledgerURL: url)
        #expect(line?.hasPrefix("Released: acme/garden-app@v1.1.0 ") == true)
        var ledger = ReleaseMergeLedger.load(url: url)
        #expect(ledger.value(repo: "acme/garden-app", sha: shaA) == "v1.1.0")
        #expect(dueMergeReleases(rules: rulesOn, repos: gardenRepos, ledger: &ledger, runner: gh).isEmpty)
        #expect(gh.creates.count == 1)
    }

    @Test("S2 every English sentence in ReleaseMerges.swift is in ReleaseMerges.txt with a reason") func machineRead() throws {
        let file = packageRoot.appendingPathComponent("Tests/CherryCoreTests/Fixtures/machine-read/ReleaseMerges.txt")
        #expect(parseMachineRead(try String(contentsOf: file, encoding: .utf8)).missingReason == [])
        let bare = untranslatedSentences(in: try sourceLines("Sources/CherryCore/ReleaseMerges.swift"), allow: "ReleaseMerges")
        #expect(bare == [], "\(bare)")
    }
}

// MARK: - CF-467 fakes

private let mergeLocks = FileManager.default.temporaryDirectory.appendingPathComponent("cherry-flow-release-merges-tests")

/// GitHub for acme/garden-app: v1.0.0 on the first commit, then one commit per merged PR, oldest first. `gh release create`
/// adds the tag and the release; the first answers of `createFailures` are failures instead.
private final class MergeGitHub: CommandRunner, @unchecked Sendable {
    private let repo = "acme/garden-app"
    private let start = String(repeating: "0", count: 40)
    private var history: [ReleaseCommit]
    private var prs: [(number: Int, title: String, body: String, sha: String, at: Date)] = []
    private var tags: [(name: String, sha: String)]
    private var releases: [String]
    var createFailures: [String] = []
    private(set) var commands: [[String]] = []
    private let lock = NSLock()
    init() {
        history = [ReleaseCommit(sha: start, subject: "chore: start", body: "")]
        tags = [("v1.0.0", start)]
        releases = ["v1.0.0"]
    }
    func merge(_ number: Int, _ sha: String, _ at: Date, title: String = "A change", body: String = "") {
        lock.withLock {
            history.append(ReleaseCommit(sha: sha, subject: "feat: \(title.lowercased())", body: ""))
            prs.append((number, title, body, sha, at))
        }
    }
    func commit(_ sha: String) -> ReleaseCommit { lock.withLock { history.first { $0.sha == sha }! } }
    var creates: [[String]] { lock.withLock { commands.filter { $0.starts(with: ["gh", "release", "create"]) } } }
    func run(_ args: [String], in dir: URL) -> CommandResult { lock.withLock { answer(args) } }
    private func answer(_ args: [String]) -> CommandResult {
        commands.append(args)
        func json(_ value: Any) -> CommandResult {
            ok(String(data: try! JSONSerialization.data(withJSONObject: value), encoding: .utf8)!)
        }
        if args.starts(with: ["gh", "pr", "list", "--repo", repo]) {
            return json(prs.map { ["number": $0.number, "title": $0.title, "body": $0.body, "mergeCommit": ["oid": $0.sha],
                                   "mergedAt": isoText($0.at)] as [String: Any] })
        }
        if args.starts(with: ["gh", "pr", "view"]), let n = Int(args[3].split(separator: "/").last ?? ""),
           let pr = prs.first(where: { $0.number == n }) {
            return json(["state": "MERGED", "mergeCommit": ["oid": pr.sha], "mergedAt": isoText(pr.at)] as [String: Any])
        }
        if args.starts(with: ["gh", "release", "list", "--repo", repo]) {
            return json(releases.reversed().map { ["tagName": $0] })
        }
        if args.starts(with: ["gh", "release", "view"]) {
            let tag = args[3]
            guard releases.contains(tag) else { return CommandResult(status: 1, out: "", err: "release not found") }
            if args.last == "targetCommitish" { return json(["targetCommitish": tags.first { $0.name == tag }!.sha]) }
            return json(["url": "https://github.com/\(repo)/releases/tag/\(tag)"])
        }
        if args.starts(with: ["gh", "api", "repos/\(repo)/tags"]) { return ok(tags.map { "\($0.name) \($0.sha)\n" }.joined()) }
        if args.starts(with: ["gh", "api", "repos/\(repo)/releases/latest"]) { return json(["tag_name": releases.last!]) }
        if args.count > 2, args[0...1] == ["gh", "api"], args[2].hasPrefix("repos/\(repo)/compare/") {
            let refs = args[2].dropFirst("repos/\(repo)/compare/".count).split(separator: "?")[0].components(separatedBy: "...")
            let baseSha = tags.first { $0.name == refs[0] }?.sha ?? refs[0]
            guard let b = history.firstIndex(where: { $0.sha == baseSha }), let h = history.firstIndex(where: { $0.sha == refs[1] }) else {
                return CommandResult(status: 1, out: "", err: "no such ref")
            }
            let commits = h > b ? Array(history[(b + 1)...h]) : []
            return json([["commits": commits.map { ["sha": $0.sha, "commit": ["message": $0.subject]] }]])
        }
        if args.starts(with: ["gh", "release", "create"]) {
            if !createFailures.isEmpty { return CommandResult(status: 1, out: "", err: createFailures.removeFirst()) }
            let target = args[args.firstIndex(of: "--target")! + 1]
            tags.append((args[3], target)); releases.append(args[3])
            return ok("")
        }
        return CommandResult(status: 1, out: "", err: "unexpected: \(args.joined(separator: " "))")
    }
}

private func replyCiting(_ sha: String) -> String { #"{"level":"minor","why":"Adds a feature.","commits":["\#(sha.prefix(7))"]}"# }
private func agentCiting(_ sha: String) -> @Sendable (String) async throws -> String { { _ in replyCiting(sha) } }

private final class Prompts: @unchecked Sendable {
    private(set) var all: [String] = []
    private let lock = NSLock()
    func ask(_ reply: String) -> @Sendable (String) async throws -> String {
        { [self] prompt in lock.withLock { all.append(prompt) }; return reply }
    }
}

private final class Waits: @unchecked Sendable {
    private(set) var seconds: [Double] = []
    private let lock = NSLock()
    var sleep: @Sendable (Double) async -> Void { { [self] s in lock.withLock { seconds.append(s) } } }
}
