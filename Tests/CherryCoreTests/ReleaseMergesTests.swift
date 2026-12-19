import Foundation
import Testing
@testable import CherryCore

// CF-463: every PR merged into a repo's base after `releaseSince` is due a release, whatever card (or none) it came from.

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
}
