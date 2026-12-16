import Foundation
import Testing
@testable import CherryCore

// CF-328: the single PR runs through riskRefresh in refresh mode with kind single. Invented repo and PR; gh, the judge,
// the clock and the waits are fakes, so nothing touches GitHub, runs a model or sleeps.

private let prURL = URL(string: "https://github.com/acme/orchard-web/pull/12")!
private let repoName = "acme/orchard-web"
private let head = "feedbeef00112233445566778899aabbccddeeff"

/// Answers each gh call by its first words, records every call, and keeps the body of every comment write.
private final class FakeGh: CommandRunner, @unchecked Sendable {
    var commands: [[String]] = []
    var bodies: [(method: String, body: String)] = []
    let diff = """
    diff --git a/src/orchard/pick.swift b/src/orchard/pick.swift
    --- a/src/orchard/pick.swift
    +++ b/src/orchard/pick.swift
    @@ -1 +1,2 @@
     let ripe = 1
    +let picked = 2

    """

    func run(_ args: [String], in dir: URL) -> CommandResult {
        commands.append(args)
        func ok(_ s: String) -> CommandResult { CommandResult(status: 0, out: s, err: "") }
        if args.starts(with: ["git", "grep"]) { return CommandResult(status: 1, out: "", err: "") }
        if args.starts(with: ["gh", "pr", "view"]) {
            return ok(#"{"number":12,"title":"Orchard release","headRefOid":"\#(head)","baseRefName":"main","isDraft":false,"state":"OPEN","mergeable":"MERGEABLE"}"#)
        }
        if args.starts(with: ["gh", "pr", "diff"]) { return ok(diff) }
        if args.starts(with: ["gh", "pr", "checks"]) { return ok(args.contains("--required") ? #"[{"name":"build"}]"# : #"[{"name":"build","bucket":"pass"}]"#) }
        if args.starts(with: ["gh", "api", "user"]) { return ok("orchard-bot\n") }
        if args.starts(with: ["gh", "api", "--include"]) {
            let method = args.contains("POST") ? "POST" : "PATCH"
            if let field = args.first(where: { $0.hasPrefix("body=@") }) {
                bodies.append((method, (try? String(contentsOfFile: String(field.dropFirst(6)), encoding: .utf8)) ?? ""))
            }
            return ok("HTTP/2.0 \(method == "POST" ? "201 Created" : "200 OK")\n\n{\"id\":31}")
        }
        if args.starts(with: ["gh", "api"]) {
            if args.contains(where: { $0.hasSuffix("/files") }) { return ok("src/orchard/pick.swift\n") }
            if args.contains(where: { $0.contains("/compare/") }) { return ok("0\n") }
            if args.contains(where: { $0.hasSuffix("/comments") }) { return ok("[[]]") }
        }
        return CommandResult(status: 1, out: "", err: "unexpected \(args)")
    }

    func count(_ prefix: [String]) -> Int { commands.filter { $0.starts(with: prefix) }.count }
    var commentCalls: Int { commands.filter { $0.contains { $0.contains("comments") } }.count }
}

/// Counts judge runs and answers one verdict: small and two-way.
private final class FakeJudge: JudgeRunner, @unchecked Sendable {
    var calls = 0
    func run(_ call: JudgeCall) async -> JudgeRunOutcome {
        calls += 1
        let verdict = #"{"blastRadius":"small","door":"two-way","why":"adds one constant in the orchard module","evidence":[]}"#
        let data = try! JSONSerialization.data(withJSONObject: ["type": "result", "is_error": false, "result": verdict])
        return .finished(CommandResult(status: 0, out: String(data: data, encoding: .utf8)!, err: ""))
    }
}

/// A dispatcher folder with auto-merge on for the repo, and an overrides file with the repo's comment and language.
private struct Setup {
    let dir: URL
    let overrides: URL
    let claude: URL

    init(riskComment: Bool? = nil, language: RiskLanguage? = nil) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cf328-\(UUID().uuidString)")
        dir = root.appendingPathComponent("dispatcher")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try #"{"repos":{"acme/orchard-web":{"autoMerge":true}}}"#.write(to: dir.appendingPathComponent("config.json"), atomically: true, encoding: .utf8)
        var o = DispatcherOverrides()
        var r = RepoOverride()
        r.riskComment = riskComment
        r.riskLanguage = language
        r.autoMerge = true
        o.repos[repoName] = r
        overrides = root.appendingPathComponent("dispatcher-overrides.json")
        try JSONEncoder().encode(o).write(to: overrides)
        let bin = root.appendingPathComponent("claude")
        try "#!/bin/sh\necho '{}'\n".write(to: bin, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin.path)
        claude = bin
    }

    var request: RiskRequest {
        singlePRRiskRequest(repo: repoName, url: prURL, dispatcherDir: dir.path, overridesPath: overrides.path, verifier: nil)
    }
}

private func refresh(_ setup: Setup, _ gh: FakeGh, _ judge: FakeJudge) async -> RiskOutput {
    await riskRefresh(setup.request, runner: gh, clock: { noon }, sleep: { _ in }, judgeRunner: judge,
                      environment: [RISK_JUDGE_CLAUDE_ENV: setup.claude.path, "PATH": "/usr/bin:/bin", "HOME": "/Users/someone"])
}

@Suite struct RiskSinglePRTests {
    @Test("single PR gets the comment and no merge") func singlePRCommentNoMerge() async throws {
        let setup = try Setup()
        let req = setup.request
        #expect(req.kind == .single)
        #expect(req.mode == .refresh)
        #expect(req.worktree == nil)
        #expect(req.allowed == nil)
        #expect(req.prURL == prURL.absoluteString)
        #expect(req.judge == riskJudgeDefaultFallback)
        #expect(req.fallback == riskJudgeDefaultFallback)

        let picked = ResolvedPick(provider: "claude", model: "claude-opus-5-5", effort: "high")
        let withVerifier = singlePRRiskRequest(repo: repoName, url: prURL, dispatcherDir: setup.dir.path,
                                               overridesPath: setup.overrides.path, verifier: picked)
        #expect(withVerifier.judge == picked)

        let gh = FakeGh(), judge = FakeJudge()
        let out = await refresh(setup, gh, judge)
        #expect(out.decision == .notApplicable)
        #expect(out.action == RiskOutput.Action.none)
        #expect(out.eligible == false)
        #expect(out.comment == .posted)
        #expect(gh.bodies.map(\.method) == ["POST"])
        #expect(gh.bodies.first?.body.contains("Not for this PR (single PR)") == true)
        #expect(gh.count(["gh", "pr", "merge"]) == 0)
        #expect(gh.count(["gh", "pr", "update-branch"]) == 0)
        #expect(judge.calls == 1)
    }

    @Test("unchanged single PR writes nothing") func unchangedSinglePRWritesNothing() async throws {
        let setup = try Setup()
        let gh = FakeGh(), judge = FakeJudge()
        // First sync posts with the judge pending, the second edits in the verdict.
        _ = await refresh(setup, gh, judge)
        let second = await refresh(setup, gh, judge)
        #expect(second.comment == .edited)
        #expect(gh.bodies.map(\.method) == ["POST", "PATCH"])
        #expect(gh.bodies.last?.body.contains("Not for this PR (single PR)") == true)

        let commandsBefore = gh.commands.count
        let third = await refresh(setup, gh, judge)
        #expect(third.comment == .unchanged)
        #expect(gh.bodies.count == 2)
        let after = gh.commands.dropFirst(commandsBefore)
        #expect(after.filter { $0.contains("POST") || $0.contains("PATCH") || $0.contains("--include") }.isEmpty)
        #expect(after.filter { $0.starts(with: ["gh", "pr", "merge"]) || $0.starts(with: ["gh", "pr", "update-branch"]) }.isEmpty)
        #expect(judge.calls == 1)
    }

    @Test("comment off skips the single PR") func commentOffSkipsSinglePR() async throws {
        let setup = try Setup(riskComment: false)
        let gh = FakeGh(), judge = FakeJudge()
        let out = await refresh(setup, gh, judge)
        #expect(out.comment == .off)
        #expect(gh.commentCalls == 0)
        #expect(gh.bodies.isEmpty)
        #expect(gh.count(["gh", "pr", "merge"]) == 0)
    }

    @Test("pt-BR single PR row") func ptBRSinglePRRow() async throws {
        let setup = try Setup(language: .ptBR)
        let gh = FakeGh(), judge = FakeJudge()
        let out = await refresh(setup, gh, judge)
        #expect(out.comment == .posted)
        let body = try #require(gh.bodies.first?.body)
        #expect(body.contains("Não vale para este PR (PR único)"))
        #expect(!body.contains("Not for this PR"))
    }

    @Test("retryLater waits the asked time before the next try") func retryLaterWait() {
        let out = RiskOutput(decision: .notApplicable, eligible: false, action: .none, head: head, reasons: [],
                             cardText: "", checks: 1, comment: .retryLater)
        #expect(singlePRRiskRetryWait(out) == Double(RISK_COMMENT_DEFAULT_WAIT))
        var posted = out
        posted.comment = .posted
        #expect(singlePRRiskRetryWait(posted) == nil)
    }

    @Test("the repo's verifier is the judge") func repoVerifierJudges() {
        var settings = AppSettings()
        var repo = RepoSettings()
        repo.models[ModelRole.verifier.rawValue] = ModelPick(provider: "claude", model: "claude-opus-5-5")
        settings.repos[repoName] = repo
        #expect(singlePRRiskVerifier(settings: settings, project: nil, repo: repoName)
                == ResolvedPick(provider: "claude", model: "claude-opus-5-5", effort: nil))
        #expect(singlePRRiskVerifier(settings: settings, project: nil, repo: "acme/other") == modelPick(.verifier, settings: settings, project: nil, repo: "acme/other").map(resolved))
    }

    @Test("a failed write or an unread PR is a problem, a written comment is not") func problems() {
        func out(_ decision: RiskDecision, _ comment: RiskOutput.Comment, _ reasons: [String] = []) -> RiskOutput {
            RiskOutput(decision: decision, eligible: false, action: .none, head: head, reasons: reasons, cardText: "", checks: 0, comment: comment)
        }
        #expect(singlePRRiskProblem(out(.notApplicable, .edited)) == nil)
        #expect(singlePRRiskProblem(out(.notApplicable, .unchanged)) == nil)
        #expect(singlePRRiskProblem(out(.notApplicable, .failed)) == "GitHub refused the comment")
        #expect(singlePRRiskProblem(out(.notEligible, .unchanged, ["could not read the PR (gh exited 1)"])) == "could not read the PR (gh exited 1)")
        #expect(singlePRRiskProblem(nil) == "the risk check did not run")
    }
}
