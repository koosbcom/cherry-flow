import Foundation
import Testing
@testable import CherryCore

// CF-372: the real GitHubPRs port over gh, with the Node dispatcher's exact arguments. Every sample is invented.

/// Answers each command by the first rule whose prefix matches; records every command.
private final class FakeRunner: CommandRunner, @unchecked Sendable {
    var rules: [([String], CommandResult)]
    var commands: [[String]] = []
    init(_ rules: [([String], CommandResult)] = []) { self.rules = rules }
    func run(_ args: [String], in dir: URL) -> CommandResult {
        commands.append(args)
        return rules.first { args.starts(with: $0.0) }?.1 ?? CommandResult(status: 0, out: "", err: "")
    }
}

private func fixture(_ name: String) throws -> String {
    try String(contentsOf: packageRoot.appendingPathComponent("Tests/CherryCoreTests/Fixtures/gh/\(name).json"), encoding: .utf8)
}
private func ok(_ out: String) -> CommandResult { CommandResult(status: 0, out: out, err: "") }
private let gh = "/opt/homebrew/bin/gh"
private let url = "https://github.com/acme/garden-app/pull/17"

@Suite struct GHPullRequestsTests {
    @Test("pr and reviews parse gh JSON") func prAndReviews() async throws {
        let runner = FakeRunner([([gh, "pr", "view", url, "--json", "reviews,headRefOid,state,mergeable"], ok(try fixture("pr-reviews"))),
                                 ([gh, "pr", "view", url, "--json"], ok(try fixture("pr-view")))])
        let prs = GHPullRequests(gh: gh, runner: runner)

        let pr = try await prs.pr(url)
        #expect(pr.number == 17 && pr.state == "OPEN" && pr.baseRef == "main" && !pr.isDraft)
        #expect(pr.headSha == "a1b2c3d4e5f60718293a4b5c6d7e8f9012345678")
        #expect(pr.additions == 42 && pr.deletions == 7 && pr.changedFiles == 2)
        #expect(pr.files == [PRFile(path: "Sources/App/Garden.swift", additions: 40, deletions: 5), PRFile(path: "README.md", additions: 2, deletions: 2)])
        #expect(pr.mergedAt == nil && pr.mergeCommit == nil)
        #expect(runner.commands[0] == [gh, "pr", "view", url, "--json",
                                       "number,state,headRefOid,additions,deletions,files,changedFiles,mergedAt,isDraft,baseRefName,mergeCommit"])

        let reviews = try await prs.reviews(url)
        #expect(reviews.state == "OPEN" && reviews.mergeable == "MERGEABLE")
        #expect(reviews.headSha == "a1b2c3d4e5f60718293a4b5c6d7e8f9012345678")
        #expect(reviews.reviews == [PRReview(author: "fern-reviewer", state: "CHANGES_REQUESTED", commit: "0000111122223333444455556666777788889999"),
                                    PRReview(author: "moss-bot", state: "APPROVED", commit: "a1b2c3d4e5f60718293a4b5c6d7e8f9012345678")])
    }

    @Test("a merged pr carries its merge commit and date") func mergedPR() async throws {
        let runner = FakeRunner([([gh, "pr", "view"], ok(try fixture("pr-view-merged")))])
        let pr = try await GHPullRequests(gh: gh, runner: runner).pr(url)
        #expect(pr.state == "MERGED" && pr.baseRef == "feature/greenhouse")
        #expect(pr.mergeCommit == "9999aaaabbbbccccddddeeeeffff000011112222")
        #expect(pr.mergedAt == ISO8601DateFormatter().date(from: "2026-11-02T14:30:00Z"))
    }

    @Test("pr throws when gh fails") func prFails() async {
        let runner = FakeRunner([([gh, "pr", "view"], CommandResult(status: 1, out: "", err: "no pull requests found"))])
        await #expect(throws: GHError.self) { try await GHPullRequests(gh: gh, runner: runner).pr(url) }
        await #expect(throws: GHError.self) { try await GHPullRequests(gh: nil, runner: runner).pr(url) }
    }

    @Test("checks read required and all checks") func checks() async throws {
        let runner = FakeRunner([([gh, "pr", "checks"], ok(try fixture("checks-required")))])
        let prs = GHPullRequests(gh: gh, runner: runner)
        #expect(try await prs.checks(url, requiredOnly: true) == [PRCheck(name: "build", bucket: "pass"), PRCheck(name: "test", bucket: "pending")])
        _ = try await prs.allChecks(url)
        #expect(runner.commands == [[gh, "pr", "checks", url, "--required", "--json", "name,bucket"],
                                    [gh, "pr", "checks", url, "--json", "name,bucket"]])
    }

    @Test("checks survive a failing gh") func checksSurviveFailure() async throws {
        // gh pr checks exits 1 when a check fails or none exist yet, sometimes with no JSON at all.
        for result in [CommandResult(status: 1, out: "", err: "no required checks reported"), ok(""), ok("not json"), CommandResult(status: 8, out: "", err: "")] {
            let prs = GHPullRequests(gh: gh, runner: FakeRunner([([gh, "pr", "checks"], result)]))
            #expect(try await prs.checks(url, requiredOnly: true) == [])
            #expect(try await prs.checks(url, requiredOnly: false) == [])
            #expect(try await prs.allChecks(url) == [])
        }
        // A failing exit with JSON on stdout still counts: gh exits 1 when a check failed.
        let failing = FakeRunner([([gh, "pr", "checks"], CommandResult(status: 1, out: #"[{"name":"build","bucket":"fail"}]"#, err: ""))])
        #expect(try await GHPullRequests(gh: gh, runner: failing).allChecks(url) == [PRCheck(name: "build", bucket: "fail")])
    }

    @Test("commit checks flatten pages") func commitChecks() async throws {
        let runner = FakeRunner([([gh, "api"], ok(try fixture("check-runs-slurp")))])
        let runs = try await GHPullRequests(gh: gh, runner: runner).commitChecks(repo: "acme/garden-app", head: "a1b2c3d")
        #expect(runs == [CommitCheck(name: "build", status: "completed", conclusion: "success"),
                         CommitCheck(name: "lint", status: "completed", conclusion: "failure"),
                         CommitCheck(name: "test", status: "in_progress", conclusion: nil)])
        #expect(runner.commands == [[gh, "api", "--paginate", "--slurp", "repos/acme/garden-app/commits/a1b2c3d/check-runs?filter=all&per_page=100"]])
    }

    @Test("merge pins the evaluated head") func mergePinsHead() async throws {
        let runner = FakeRunner()
        let prs = GHPullRequests(gh: gh, runner: runner)
        try await prs.merge(url: url, sha: "a1b2c3d4")
        try await prs.merge(url, head: "b2c3d4e5", method: .merge)
        #expect(runner.commands == [[gh, "pr", "merge", url, "--squash", "--match-head-commit=a1b2c3d4"],
                                    [gh, "pr", "merge", url, "--merge", "--match-head-commit=b2c3d4e5"]])
        let refusing = FakeRunner([([gh, "pr", "merge"], CommandResult(status: 1, out: "", err: "head branch was modified"))])
        await #expect(throws: GHError.self) { try await GHPullRequests(gh: gh, runner: refusing).merge(url: url, sha: "a1b2c3d4") }
    }

    @Test("rerun only failed runs, once each") func rerunFailed() async throws {
        let runner = FakeRunner([([gh, "pr", "checks"], CommandResult(status: 1, out: try fixture("checks-rerun"), err: ""))])
        let count = try await GHPullRequests(gh: gh, runner: runner).rerunFailed(url)
        #expect(count == 1)
        #expect(runner.commands == [[gh, "pr", "checks", url, "--json", "bucket,link"],
                                    [gh, "run", "rerun", "5550001", "--failed", "--repo", "acme/garden-app"]])
    }

    @Test("rerun with no readable checks reruns nothing") func rerunNothing() async throws {
        let runner = FakeRunner([([gh, "pr", "checks"], CommandResult(status: 1, out: "", err: "boom"))])
        #expect(try await GHPullRequests(gh: gh, runner: runner).rerunFailed(url) == 0)
        #expect(runner.commands.count == 1)
    }
}
