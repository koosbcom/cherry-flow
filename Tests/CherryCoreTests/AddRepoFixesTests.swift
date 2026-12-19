import Foundation
import Testing
@testable import CherryCore

// CF-422 round 1 (F1–F7): the verifier's findings on Add repo…. Every name here is invented.
@Suite struct AddRepoFixesTests {
    private func row(_ folder: String, _ github: String, create: Bool = false, t3: String? = nil, branch: String = "main") -> SheetRepo {
        SheetRepo(folder: folder, github: github, createRemote: create, baseBranch: branch, requireCi: false, needsRequiredCheck: false, t3Project: t3)
    }
    private func settings() -> AppSettings {
        var s = AppSettings()
        s.models[.builder] = ModelPick(provider: "claudeAgent", model: "opus")
        s.models[.verifier] = ModelPick(provider: "codex", model: "gpt-x")
        return s
    }
    private func step9(_ repos: [String: String], business: String) -> ProjectStep9 {
        var sheet = ProjectSheet(name: business, business: business)
        sheet.repos = repos.map { row($0.value, $0.key, t3: "t3") }
        var s = ProjectStep9(); s.added = addedProject(from: sheet, settings: settings(), configPicks: [:])
        return s
    }

    final class Runner: CommandRunner, @unchecked Sendable {
        let status: Int32
        var asked: [[String]] = []
        init(_ status: Int32) { self.status = status }
        func run(_ args: [String], in dir: URL) -> CommandResult { asked.append(args); return CommandResult(status: status, out: "", err: "") }
    }

    @Test("F1 a served repo with no business, counted by the plan check's fallback, is listed as config.json")
    func unownedConfigRepo() {
        let list = projectRepoSources(project: "Orchard", business: "orchard", served: ["example-org/shared-lib"], configRepos: [:],
                                      projects: [:], cardRepos: [], configServed: ["example-org/shared-lib"])
        #expect(list == [ProjectRepo(repo: "example-org/shared-lib", source: .config)])
        #expect(planCheckRepos(project: "Orchard", served: ["example-org/shared-lib"], cardRepos: [], added: []) == ["example-org/shared-lib"])
    }

    @Test("F1 config.json's owner wins over another project's old added entry")
    func configOwnerWins() {
        let list = projectRepoSources(project: "Orchard", business: "orchard", served: ["example-org/api"], configRepos: ["example-org/api": "orchard"],
                                      projects: ["Meadow": step9(["example-org/api": "/w/api"], business: "meadow")], cardRepos: [],
                                      configServed: ["example-org/api"])
        #expect(list == [ProjectRepo(repo: "example-org/api", source: .config)])
    }

    @Test("F2 in a folder of two repos, the one with its own T3 project keeps it and the other gets a T3 step")
    func childT3Projects() {
        let detected = [DetectedRepo(folder: "/w/mono", children: [DetectedRepo(folder: "/w/mono/a", github: "example-org/a", isGit: true),
                                                                    DetectedRepo(folder: "/w/mono/b", github: "example-org/b", isGit: true)])]
        var e = ExistingProject(); e.t3Projects["/w/mono/a"] = "t3-a"
        let rows = addRepoRows(detected: detected, existing: e, owner: "example-org")
        #expect(rows.first { $0.github == "example-org/a" }?.t3Project == "t3-a")
        #expect(rows.first { $0.github == "example-org/b" }?.t3Project == nil)
        let steps = repoSetupPlan(rows, project: "Orchard", existing: e, detected: detected)
        guard case .skipped? = steps.first(where: { $0.kind == .t3Project(folder: "/w/mono/a") })?.state else { Issue.record("\(steps)"); return }
        #expect(steps.first { $0.kind == .t3Project(folder: "/w/mono") }?.state == .waiting)
    }

    @Test("F3 a repo the project already added is refused in any spelling, and the merge never overwrites it")
    func ownRepoRefused() {
        let p = addRepoProblems([row("/new", "Example-Org/API")], project: "Orchard", detected: [DetectedRepo(folder: "/new", github: "Example-Org/API", isGit: true)],
                                otherRepos: [:], configRepos: [], configTaken: [], ownRepos: ["example-org/api"])
        #expect(p["Example-Org/API"]?.contains { $0.contains("already one of Orchard's repos") } == true, "\(p)")
        let old = step9(["example-org/api": "/old"], business: "orchard").added
        let merged = addedWithNewRepos([row("/new", "example-org/api", t3: "t3")], into: old, business: "orchard", wip: 2,
                                       existing: ExistingProject(), settings: settings(), configPicks: [:])
        #expect(merged.repos["example-org/api"]?.localPath == "/old")
    }

    @Test("F5 a branch Git refuses is a row problem before Add")
    func branchChecked() {
        for bad in ["bad:branch", "", "-x", "a..b", "a b", "x.lock", "a/"] { #expect(!isPushableBranch(bad), "\(bad)") }
        for good in ["main", "release/1.2", "feature_x-y"] { #expect(isPushableBranch(good), "\(good)") }
        let p = addRepoProblems([row("/w/a", "example-org/a", branch: "bad:branch")], project: "Orchard",
                                detected: [DetectedRepo(folder: "/w/a", github: "example-org/a", isGit: true)], otherRepos: [:], configRepos: [], configTaken: [])
        #expect(p["example-org/a"]?.contains { $0.contains("not a branch name Git takes") } == true, "\(p)")
    }

    @Test("F7 a repo whose branch GitHub lacks gets the push step again; ls-remote never prompts and must name the exact ref")
    func unpushedGetsPush() {
        let steps = repoSetupPlan([row("/w/a", "example-org/a", t3: "t3")], project: "Orchard", existing: ExistingProject(), unpushed: ["example-org/a"])
        #expect(steps.first?.kind == .push(repo: "example-org/a") && steps.first?.state == .needsApproval)
        let absent = Runner(2), offline = Runner(128)
        #expect(githubHasBranch(folder: "/w/a", repo: "example-org/a", branch: "main", runner: absent) == false)
        #expect(githubHasBranch(folder: "/w/a", repo: "example-org/a", branch: "main", runner: offline) == nil)
        #expect(absent.asked.last?.contains("GIT_TERMINAL_PROMPT=0") == true)
        // F13: ls-remote matches by suffix; only the exact ref counts.
        #expect(!lsRemoteHasRef("abc\trefs/heads/archive/refs/heads/main\n", "refs/heads/main"))
        #expect(lsRemoteHasRef("abc\trefs/heads/archive/refs/heads/main\ndef\trefs/heads/main\n", "refs/heads/main"))
        #expect(!lsRemoteHasRef("", "refs/heads/main"))
    }
}

// CF-422 round 2 (F1, F5, F10): the same rule on both sides.
@Suite struct AddRepoRound2Tests {
    final class Remotes: CommandRunner, @unchecked Sendable {
        var asked: [[String]] = []
        func run(_ args: [String], in dir: URL) -> CommandResult {
            asked.append(args)
            if args == ["git", "remote"] { return CommandResult(status: 0, out: "upstream\n", err: "") }
            if args == ["git", "remote", "get-url", "upstream"] { return CommandResult(status: 0, out: "git@github.com:example-org/api.git\n", err: "") }
            if args.contains("ls-remote") { return CommandResult(status: 0, out: "abc\trefs/heads/\(args.last?.split(separator: "/").last ?? "")\n", err: "") }
            return CommandResult(status: 0, out: "", err: "")
        }
    }

    @Test("F5 HEAD is refused on the sheet, as Git and the push refuse it")
    func headRefused() {
        #expect(!isPushableBranch("HEAD"))
        #expect(throws: SetupFailure.self) { try pushBase(folder: "/w/a", repo: "example-org/a", branch: "HEAD", hasPrivacyCheck: false, runner: Remotes()) }
    }

    @Test("F10 the branch is asked of the remote that points at the GitHub repo, whatever its name")
    func upstreamRemote() {
        let r = Remotes()
        #expect(githubHasBranch(folder: "/w/api", repo: "example-org/api", branch: "main", runner: r) == true)
        #expect(r.asked.last?.contains("upstream") == true && r.asked.last?.contains("origin") == false)
    }

    @Test("F1 Settings and the plan check pick the same repos: config.json's own repo counts even when cards name another")
    func sameSelection() {
        let list = projectRepoSources(project: "Orchard", business: "orchard", served: ["example-org/config", "example-org/card"],
                                      configRepos: ["example-org/config": "orchard"], projects: [:], cardRepos: ["example-org/card"],
                                      configServed: ["example-org/config"])
        #expect(list.map(\.repo) == ["example-org/card", "example-org/config"])
    }

    @Test("F1 an old card naming another project's repo does not switch off the fallback")
    func claimedCardKeepsFallback() {
        let list = projectRepoSources(project: "Orchard", business: "orchard", served: ["example-org/meadow-api", "example-org/shared-lib"],
                                      configRepos: ["example-org/meadow-api": "meadow"], projects: [:], cardRepos: ["example-org/meadow-api"],
                                      configServed: ["example-org/meadow-api", "example-org/shared-lib"])
        #expect(list == [ProjectRepo(repo: "example-org/shared-lib", source: .config)])
    }
}
