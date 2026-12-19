import Foundation
import Testing
@testable import CherryCore

// CF-332: the risk pieces end to end. riskRefresh, the gate and riskMerged run against a GitHub kept in memory
// (paged comments, heads, checks, compare, merges), the overrides come from AppSettings through
// dispatcherOverridesReadingLocks, risk-state.json and risk-log.jsonl live in a temporary folder, and the worktree
// is a real git repo whose HEAD is the fake PR's head. Repos, PRs and people are invented; nothing reaches the network.

private let fixtures = packageRoot.appendingPathComponent("Tests/CherryCoreTests/Fixtures/risk-e2e")
private let lockReason = "Auto-merge is limited to one repo of this owner by the dispatcher's rule"

/// GitHub as `gh` sees it, in memory. Every gh call is recorded; git calls go to the real git.
private final class FakeGitHub: CommandRunner, @unchecked Sendable {
    struct Comment { var id: Int; var login: String; var body: String }
    struct PR {
        var repo: String
        var number: Int
        var head: String
        var files: [String]
        var checks: [(name: String, bucket: String)] = [("build", "pass")]
        var required = ["build"]
        var comments: [Comment] = []
        var url: String { "https://github.com/\(repo)/pull/\(number)" }
    }

    var prs: [PR] = []
    var login = "cherry-bot"
    /// Comments per page of `gh api --paginate --slurp`.
    var pageSize = 30
    var nextID = 9000
    var calls: [[String]] = []
    private let git = ProcessRunner()

    @discardableResult
    func addPR(_ repo: String, _ number: Int, head: String, files: [String] = ["src/util/date.ts"]) -> String {
        prs.append(PR(repo: repo, number: number, head: head, files: files))
        return prs.last!.url
    }

    func pr(_ url: String) -> PR? { prs.first { $0.url == url } }
    func update(_ url: String, _ change: (inout PR) -> Void) {
        if let i = prs.firstIndex(where: { $0.url == url }) { change(&prs[i]) }
    }
    func addComment(_ url: String, login: String, body: String) -> Int {
        nextID += 1
        let id = nextID
        update(url) { $0.comments.append(Comment(id: id, login: login, body: body)) }
        return id
    }
    func comment(_ id: Int) -> Comment? { prs.flatMap(\.comments).first { $0.id == id } }
    func riskComments(_ url: String) -> [Comment] {
        pr(url)?.comments.filter { $0.login == login && $0.body.hasPrefix(RISK_COMMENT_MARKER) } ?? []
    }

    func count(_ prefix: [String]) -> Int { calls.filter { $0.starts(with: prefix) }.count }
    var writes: [String] { calls.compactMap { $0.contains("POST") ? "POST" : $0.contains("PATCH") ? "PATCH" : nil } }
    var merges: Int { count(["gh", "pr", "merge"]) }

    func run(_ args: [String], in dir: URL) -> CommandResult {
        if args.first == "git" { return git.run(args, in: dir) }
        calls.append(args)
        func ok(_ s: String) -> CommandResult { CommandResult(status: 0, out: s, err: "") }
        func json(_ v: Any) -> String { String(data: try! JSONSerialization.data(withJSONObject: v), encoding: .utf8)! }
        let missing = CommandResult(status: 1, out: "", err: "HTTP 404: Not Found")

        if args.starts(with: ["gh", "pr"]), args.count > 3 {
            guard let pr = pr(args[3]) else { return missing }
            switch args[2] {
            case "view":
                return ok(json(["number": pr.number, "title": "Date helper", "headRefOid": pr.head, "baseRefName": "main",
                                "isDraft": false, "state": "OPEN", "mergeable": "MERGEABLE"]))
            case "diff": return ok(Self.diff(pr))
            case "checks":
                if args.contains("--required") { return ok(json(pr.required.map { ["name": $0] })) }
                return ok(json(pr.checks.map { ["name": $0.name, "bucket": $0.bucket] }))
            case "merge", "update-branch": return ok("")
            default: return missing
            }
        }
        guard args.starts(with: ["gh", "api"]) else { return missing }
        if args.contains("user") { return ok(login + "\n") }
        if let path = args.first(where: { $0.hasPrefix("repos/") }) {
            let parts = path.split(separator: "/").map(String.init)
            let repo = parts.count > 2 ? "\(parts[1])/\(parts[2])" : ""
            if args.contains("--include") {
                let body = args.first { $0.hasPrefix("body=@") }
                    .flatMap { try? String(contentsOfFile: String($0.dropFirst(6)), encoding: .utf8) } ?? ""
                if args.contains("PATCH"), let id = Int(parts.last ?? "") {
                    guard comment(id) != nil else { return CommandResult(status: 1, out: "HTTP/2.0 404 Not Found\n\n{}", err: "") }
                    for i in prs.indices { for j in prs[i].comments.indices where prs[i].comments[j].id == id { prs[i].comments[j].body = body } }
                    return ok("HTTP/2.0 200 OK\n\n{\"id\":\(id)}")
                }
                if args.contains("POST"), let n = Int(parts[4]) {
                    let id = addComment("https://github.com/\(repo)/pull/\(n)", login: login, body: body)
                    return ok("HTTP/2.0 201 Created\n\n{\"id\":\(id)}")
                }
                return missing
            }
            if parts.count == 6, parts[3] == "issues", parts[4] == "comments", let id = Int(parts[5]) {
                guard let c = comment(id) else { return missing }
                return ok(json(["id": c.id, "body": c.body]))
            }
            if parts.count == 6, parts[3] == "issues", parts[5] == "comments", let n = Int(parts[4]) {
                let all = (pr("https://github.com/\(repo)/pull/\(n)")?.comments ?? [])
                    .map { ["id": $0.id, "user": ["login": $0.login], "body": $0.body] as [String: Any] }
                let pages = stride(from: 0, to: max(all.count, 1), by: pageSize).map { Array(all[$0..<min($0 + pageSize, all.count)]) }
                return ok(json(pages))
            }
            if parts.count == 6, parts[3] == "pulls", parts[5] == "files", let n = Int(parts[4]) {
                return ok((pr("https://github.com/\(repo)/pull/\(n)")?.files ?? []).joined(separator: "\n") + "\n")
            }
            if parts.count > 3, parts[3] == "compare" { return ok("0\n") }
        }
        return missing
    }

    /// One added line per file, naming the head, so a new head is a new diff.
    static func diff(_ pr: PR) -> String {
        pr.files.map { f in
            "diff --git a/\(f) b/\(f)\n--- a/\(f)\n+++ b/\(f)\n@@ -1 +1,2 @@\n // context\n+// changed at \(pr.head.prefix(7))\n"
        }.joined()
    }
}

/// The judge: answers the fixture's verdict (small, two-way) in the `--output-format json` envelope, and counts calls.
private final class FakeJudge: JudgeRunner, @unchecked Sendable {
    var calls = 0
    func run(_ call: JudgeCall) async -> JudgeRunOutcome {
        calls += 1
        let verdict = (try? String(contentsOf: fixtures.appendingPathComponent("verdict.json"), encoding: .utf8)) ?? ""
        let data = try! JSONSerialization.data(withJSONObject: ["type": "result", "is_error": false, "result": verdict])
        return .finished(CommandResult(status: 0, out: String(data: data, encoding: .utf8)!, err: ""))
    }
}

/// A dispatcher folder, the overrides Cherry Flow writes for `settings`, and a git worktree from the fixture repo.
private struct World {
    let dir: URL
    let overridesURL: URL
    let overrides: DispatcherOverrides
    let worktree: URL
    let claude: URL
    let gh = FakeGitHub()
    let judge = FakeJudge()

    init(settings: AppSettings, locks: AutoMergeLocks? = nil) throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("cf332-\(UUID().uuidString)")
        dir = root.appendingPathComponent("dispatcher")
        worktree = root.appendingPathComponent("web-dsp-e2e1")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        try #"{"repos":{}}"#.write(to: dir.appendingPathComponent("config.json"), atomically: true, encoding: .utf8)
        if let locks {
            try JSONEncoder().encode(locks).write(to: dir.appendingPathComponent("auto-merge-locks.json"))
        }
        overrides = dispatcherOverridesReadingLocks(settings: settings, projects: [:], vaultFolders: [:], dispatcherDir: dir) { _ in nil }
        overridesURL = root.appendingPathComponent("dispatcher-overrides.json")
        try JSONEncoder().encode(overrides).write(to: overridesURL)

        // `cp -R`, not FileManager.copyItem: on Linux, copyItem also copies the folder's attributes and fails with EPERM
        // while another suite copies the same fixture at the same time.
        let copy = ProcessRunner().run(["cp", "-R", fixtures.appendingPathComponent("repo").path, worktree.path], in: root)
        try #require(copy.status == 0, "\(copy.err)")
        claude = root.appendingPathComponent("claude")
        try "#!/bin/sh\nexit 1\n".write(to: claude, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: claude.path)
        try git(["init", "-q", "-b", "main"])
        try git(["add", "."])
        try git(["commit", "-q", "-m", "date helper"])
    }

    @discardableResult
    func git(_ args: [String]) throws -> String {
        let r = ProcessRunner().run(["git", "-c", "user.name=Test", "-c", "user.email=test@example.invalid",
                                     "-c", "commit.gpgsign=false"] + args, in: worktree)
        guard r.status == 0 else { throw CocoaError(.fileWriteUnknown, userInfo: [NSDebugDescriptionErrorKey: r.err]) }
        return r.out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var head: String { (try? git(["rev-parse", "HEAD"])) ?? "" }

    /// A new commit on the worktree: what a push of the PR branch leaves behind.
    func push(_ line: String) throws -> String {
        let file = worktree.appendingPathComponent("src/util/date.ts")
        try (String(contentsOf: file, encoding: .utf8) + "// \(line)\n").write(to: file, atomically: true, encoding: .utf8)
        try git(["commit", "-q", "-am", line])
        return head
    }

    func request(_ mode: RiskRequest.Mode, _ url: String, verified: String? = nil) -> RiskRequest {
        RiskRequest(mode: mode, dir: dir.path, overridesPath: overridesURL.path, card: "e2e1", prURL: url, kind: .task,
                    worktree: worktree.path, verifiedHead: verified, allowed: true,
                    judge: riskJudgeDefaultFallback, fallback: riskJudgeDefaultFallback)
    }

    func run(_ req: RiskRequest) async -> RiskOutput {
        await riskRefresh(req, runner: gh, clock: { noon }, sleep: { _ in }, judgeRunner: judge,
                          environment: [RISK_JUDGE_CLAUDE_ENV: claude.path, "PATH": "/usr/bin:/bin", "HOME": "/Users/someone"])
    }

    var logLines: [String] {
        ((try? String(contentsOf: dir.appendingPathComponent("risk-log.jsonl"), encoding: .utf8)) ?? "")
            .split(separator: "\n").map(String.init)
    }
}

private func repoSettings(_ change: (inout RepoSettings) -> Void) -> RepoSettings {
    var r = RepoSettings()
    change(&r)
    return r
}

/// The table rows above the first `<details>`, as (label, rating, why).
private func tableRows(_ body: String) -> [[String]] {
    let top = body.components(separatedBy: "<details>").first ?? ""
    return top.split(separator: "\n").map(String.init)
        .filter { $0.hasPrefix("| ") && !$0.hasPrefix("|---") }
        .dropFirst()  // the header
        .map { row in row.split(separator: "|", omittingEmptySubsequences: false).dropFirst().dropLast()
            .map { $0.trimmingCharacters(in: .whitespaces) } }
}

@Suite struct RiskEndToEndTests {
    @Test("S1 one risk comment, edited for the new head") func s1OneCommentEditedInPlace() async throws {
        let w = try World(settings: AppSettings())
        let first = w.head
        let url = w.gh.addPR("ACME/web", 1, head: first)
        let quoted = "\(RISK_COMMENT_MARKER) head=\(first) -->\nQuoting the bot: is this rating right?"
        let humanID = w.gh.addComment(url, login: "a-reviewer", body: quoted)

        let posted = await w.run(w.request(.refresh, url))
        #expect(posted.comment == .posted)

        let second = try w.push("handle the epoch")
        w.gh.update(url) { $0.head = second }
        let edited = await w.run(w.request(.refresh, url))
        #expect(edited.comment == .edited)
        #expect(edited.head == second)
        #expect(w.gh.writes == ["POST", "PATCH"])

        let mine = w.gh.riskComments(url)
        #expect(mine.count == 1)
        let body = try #require(mine.first?.body)
        let lines = body.split(separator: "\n", omittingEmptySubsequences: true)
        #expect(lines.first == "<!-- cherry-flow:risk v1 head=\(second) -->")
        #expect(lines.dropFirst().first?.hasPrefix("## Cherry Flow risk:") == true)
        let rows = tableRows(body)
        #expect(rows.count == 5)
        #expect(rows.allSatisfy { $0.count == 3 && !$0[2].isEmpty }, "\(rows)")
        #expect(w.gh.comment(humanID)?.body == quoted)
        #expect(w.gh.merges == 0)

        // The risk comment sits on page 2 and the state lost it: it is still found and edited, never posted again.
        w.gh.pageSize = 2
        let url2 = w.gh.addPR("ACME/web", 2, head: second)
        _ = w.gh.addComment(url2, login: "a-reviewer", body: "Looks fine to me.")
        _ = w.gh.addComment(url2, login: "a-reviewer", body: quoted)
        let oldID = w.gh.addComment(url2, login: w.gh.login, body: "\(RISK_COMMENT_MARKER) head=\(first) -->\n\n## Cherry Flow risk: old")
        let again = await w.run(w.request(.refresh, url2))
        #expect(again.comment == .edited)
        #expect(w.gh.riskComments(url2).map(\.id) == [oldID])
        #expect(w.gh.comment(oldID)?.body.hasPrefix("<!-- cherry-flow:risk v1 head=\(second) -->") == true)
        #expect(w.gh.writes == ["POST", "PATCH", "PATCH"])
    }

    @Test("S2 small runtime card auto-merges at the rated head") func s2SmallRuntimeAutoMerges() async throws {
        var settings = AppSettings()
        settings.repos["ACME/web"] = repoSettings { $0.autoMerge = true; $0.mergeReaches = .nothing }
        let w = try World(settings: settings)
        #expect(w.overrides.repos["ACME/web"]?.autoMerge == true)
        let head = w.head
        let url = w.gh.addPR("ACME/web", 3, head: head)

        let gate = await w.run(w.request(.gate, url, verified: head))
        #expect(gate.action == .merge)
        #expect(gate.eligible)
        #expect(gate.head == head)
        #expect(gate.cardText.hasPrefix("Auto-merged"))
        #expect(gate.cardText.contains("two-way, small"))
        #expect(w.judge.calls == 1)
        #expect(w.gh.merges == 0)

        let mergeSha = "5eed5eed5eed5eed5eed5eed5eed5eed5eed5eed"
        let merged = await riskMerged(dir: w.dir.path, card: "e2e1", prURL: url, head: head, mergeSha: mergeSha,
                                      runner: w.gh, clock: { noon }, overridesPath: w.overridesURL.path)
        #expect(merged.decision == .merged)
        let last = try #require(w.logLines.last)
        #expect(last.contains(#""decision":"merged""#))
        #expect(last.contains(#""head":"\#(head)""#))
        #expect(last.contains(#""mergeSha":"\#(mergeSha)""#))
        let body = try #require(w.gh.riskComments(url).first?.body)
        #expect(body.contains("Merged at 5eed5ee"))
        #expect(w.gh.riskComments(url).count == 1)
    }

    @Test("S3 single PR gets the comment and waits for the rollout") func s3SinglePRCommentOnly() async throws {
        var settings = AppSettings()
        settings.repos["ACME/web"] = repoSettings { $0.autoMerge = true }
        let w = try World(settings: settings)
        let head = w.head
        let url = w.gh.addPR("ACME/web", 7, head: head)
        let note = """
        Builder | Single PR: ACME/web#7@\(head.prefix(7))
        PR link: \(url)
        Checks: ACME/web: green
        Task: e2e1 Date helper | commits: 1111111 | review: 1 round, PASS
        """
        let before = try #require(rolloutChoice(note: note))
        #expect(before.approveAnswer == "approve ACME/web@\(head.prefix(7))")

        let req = singlePRRiskRequest(repo: "ACME/web", url: URL(string: url)!, dispatcherDir: w.dir.path,
                                      overridesPath: w.overridesURL.path, verifier: nil)
        let first = await w.run(req)
        let second = await w.run(req)
        #expect(first.decision == .notApplicable && second.decision == .notApplicable)
        #expect(first.action == RiskOutput.Action.none && second.action == RiskOutput.Action.none)
        let body = try #require(w.gh.riskComments(url).first?.body)
        #expect(body.contains("Not for this PR (single PR)"))
        #expect(w.gh.riskComments(url).count == 1)
        #expect(w.gh.merges == 0)
        #expect(w.gh.count(["gh", "pr", "update-branch"]) == 0)

        #expect(rolloutChoice(note: note) == before)
    }

    @Test("S4 comment off and locked owner") func s4CommentOffAndLock() async throws {
        var settings = AppSettings()
        settings.repos["ACME/api"] = repoSettings { $0.riskComment = false; $0.autoMerge = true }
        settings.repos["ACME/forge"] = repoSettings { $0.autoMerge = true }
        let w = try World(settings: settings, locks: ["ACME/api": lockReason])
        #expect(w.overrides.repos["ACME/api"]?.autoMerge == nil)
        #expect(w.overrides.repos["ACME/api"]?.riskComment == false)
        #expect(w.overrides.repos["ACME/forge"]?.autoMerge == true)

        let head = w.head
        let api1 = w.gh.addPR("ACME/api", 11, head: head)
        let api2 = w.gh.addPR("ACME/api", 12, head: head)
        for url in [api1, api2] {
            let out = await w.run(w.request(.refresh, url))
            #expect(out.comment == .off)
        }
        #expect(w.gh.writes.isEmpty)
        #expect(!w.gh.calls.contains { $0.contains { $0.contains("comments") } })

        let locked = await w.run(w.request(.gate, api1, verified: head))
        #expect(locked.decision == .notEligible)
        #expect(locked.action == RiskOutput.Action.none)
        #expect(locked.reasons.contains(lockReason))
        #expect(locked.cardText == "Not eligible: \(lockReason)")

        let forge = w.gh.addPR("ACME/forge", 13, head: head)
        let open = await w.run(w.request(.gate, forge, verified: head))
        #expect(open.action == .merge)
        #expect(open.head == head)
        #expect(w.gh.merges == 0)
    }

    @Test("S5 workflow change or skipping check is refused with reasons") func s5WorkflowOrSkippingRefused() async throws {
        var settings = AppSettings()
        settings.repos["ACME/web"] = repoSettings { $0.autoMerge = true; $0.mergeReaches = .nothing }
        let w = try World(settings: settings)
        let head = w.head

        let ci = w.gh.addPR("ACME/web", 21, head: head, files: [".github/workflows/ci.yml"])
        let ciOut = await w.run(w.request(.gate, ci, verified: head))
        #expect(ciOut.decision == .notEligible)
        #expect(ciOut.action == RiskOutput.Action.none)
        #expect(ciOut.cardText.hasPrefix("Not eligible:"))
        #expect(ciOut.cardText.contains("ci:"))

        let skip = w.gh.addPR("ACME/web", 22, head: head)
        w.gh.update(skip) { $0.checks = [("build", "pass"), ("deploy", "skipping")] }
        let skipOut = await w.run(w.request(.gate, skip, verified: head))
        #expect(skipOut.decision == .notEligible)
        #expect(skipOut.action == RiskOutput.Action.none)
        #expect(skipOut.cardText.hasPrefix("Not eligible:"))
        #expect(skipOut.cardText.contains("check deploy skipping"))

        #expect(w.gh.merges == 0)
    }
}
