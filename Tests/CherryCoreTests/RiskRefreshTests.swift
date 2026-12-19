import Foundation
import Testing
@testable import CherryCore

// CF-326: riskRefresh joins the pieces for one PR. Invented repo and PR; the gh calls, the judge, the clock and the
// waits are all fakes, so nothing touches GitHub, runs a model or sleeps.

private let prURL = "https://github.com/acme/garden-api/pull/7"
private let repoName = "acme/garden-api"
private let head = "abc1234def5678abc1234def5678abc1234def56"
private let otherHead = "0000000111111122222223333333444444455555"

/// Answers each command by its first words, records every call, and keeps the body of every comment write.
private final class FakeGh: CommandRunner, @unchecked Sendable {
    var commands: [[String]] = []
    var bodies: [(method: String, body: String)] = []
    var mergeable = "MERGEABLE"
    var checks = #"[{"name":"build","bucket":"pass"}]"#
    var behind = "0\n"
    var worktreeHead = head
    let diff = """
    diff --git a/src/garden/water.swift b/src/garden/water.swift
    --- a/src/garden/water.swift
    +++ b/src/garden/water.swift
    @@ -1 +1,2 @@
     let a = 1
    +let b = 2

    """

    func run(_ args: [String], in dir: URL) -> CommandResult {
        commands.append(args)
        func ok(_ s: String) -> CommandResult { CommandResult(status: 0, out: s, err: "") }
        if args.starts(with: ["git", "-C"]), args.contains("rev-parse") { return ok(worktreeHead + "\n") }
        if args.starts(with: ["git", "grep"]) { return CommandResult(status: 1, out: "", err: "") }
        if args.starts(with: ["gh", "pr", "view"]) {
            return ok(#"{"number":7,"title":"Water the garden","headRefOid":"\#(head)","baseRefName":"main","isDraft":false,"state":"OPEN","mergeable":"\#(mergeable)"}"#)
        }
        if args.starts(with: ["gh", "pr", "diff"]) { return ok(diff) }
        if args.starts(with: ["gh", "pr", "checks"]) { return ok(args.contains("--required") ? #"[{"name":"build"}]"# : checks) }
        if args.starts(with: ["gh", "pr", "update-branch"]) { return ok("") }
        if args.starts(with: ["gh", "api", "user"]) { return ok("garden-bot\n") }
        if args.starts(with: ["gh", "api", "--include"]) {
            let method = args.contains("POST") ? "POST" : "PATCH"
            if let field = args.first(where: { $0.hasPrefix("body=@") }) {
                bodies.append((method, (try? String(contentsOfFile: String(field.dropFirst(6)), encoding: .utf8)) ?? ""))
            }
            return ok("HTTP/2.0 \(method == "POST" ? "201 Created" : "200 OK")\n\n{\"id\":11}")
        }
        if args.starts(with: ["gh", "api"]) {
            if args.contains(where: { $0.hasSuffix("/files") }) { return ok("src/garden/water.swift\n") }
            if args.contains(where: { $0.contains("/compare/") }) { return ok(behind) }
            if args.contains(where: { $0.hasSuffix("/comments") }) { return ok("[[]]") }
        }
        return CommandResult(status: 1, out: "", err: "unexpected \(args)")
    }

    func count(_ prefix: [String]) -> Int { commands.filter { $0.starts(with: prefix) }.count }
    var writes: Int { bodies.count }
    var commentCalls: Int { commands.filter { $0.contains { $0.contains("comments") } }.count }
}

/// Counts judge runs and answers one verdict: small and two-way.
private final class FakeJudge: JudgeRunner, @unchecked Sendable {
    var calls = 0
    func run(_ call: JudgeCall) async -> JudgeRunOutcome {
        calls += 1
        let verdict = #"{"blastRadius":"small","door":"two-way","why":"adds one constant in the garden module","evidence":[]}"#
        let data = try! JSONSerialization.data(withJSONObject: ["type": "result", "is_error": false, "result": verdict])
        return .finished(CommandResult(status: 0, out: String(data: data, encoding: .utf8)!, err: ""))
    }
}

private actor Waits {
    var seconds: [Double] = []
    func add(_ s: Double) { seconds.append(s) }
}

/// A dispatcher folder with config.json (auto-merge on for the repo), an overrides file and a worktree folder.
private struct Setup {
    let dir: URL
    let overrides: URL
    let worktree: URL
    let claude: URL

    init(riskComment: Bool? = nil) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cf326-\(UUID().uuidString)")
        dir = root.appendingPathComponent("dispatcher")
        worktree = root.appendingPathComponent("worktree")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: worktree, withIntermediateDirectories: true)
        try #"{"repos":{"acme/garden-api":{"autoMerge":true}},"maxDiffLines":400}"#.write(to: dir.appendingPathComponent("config.json"), atomically: true, encoding: .utf8)
        var o = DispatcherOverrides()
        var r = RepoOverride()
        r.riskComment = riskComment
        r.mergeReaches = .prod
        o.repos[repoName] = r
        overrides = root.appendingPathComponent("dispatcher-overrides.json")
        try JSONEncoder().encode(o).write(to: overrides)
        let bin = root.appendingPathComponent("claude")
        try "#!/bin/sh\necho '{}'\n".write(to: bin, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin.path)
        claude = bin
    }

    func request(_ mode: RiskRequest.Mode, kind: RiskPRKind = .task, worktree: Bool = true) -> RiskRequest {
        RiskRequest(mode: mode, dir: dir.path, overridesPath: overrides.path, card: "CF-900", prURL: prURL, kind: kind,
                    worktree: worktree ? self.worktree.path : nil, verifiedHead: head, allowed: true)
    }

    func log() -> [RiskLogLine] { readRiskLog(dir.appendingPathComponent("risk-log.jsonl")) }
}

private func refresh(_ req: RiskRequest, _ gh: FakeGh, _ judge: FakeJudge, _ setup: Setup, _ waits: Waits = Waits()) async -> RiskOutput {
    await riskRefresh(req, runner: gh, clock: { noon }, sleep: { await waits.add($0) }, judgeRunner: judge,
                      environment: [RISK_JUDGE_CLAUDE_ENV: setup.claude.path, "PATH": "/usr/bin:/bin", "HOME": "/Users/someone"])
}

@Suite struct RiskRefreshTests {
    @Test("refresh posts pending, then the verdict, then nothing") func refreshPendingVerdictNothing() async throws {
        let setup = try Setup()
        let gh = FakeGh(), judge = FakeJudge()

        let first = await refresh(setup.request(.refresh), gh, judge, setup)
        #expect(first.comment == .posted)
        #expect(gh.bodies.map(\.method) == ["POST"])
        #expect(gh.bodies.first?.body.contains("the AI judge has not answered for this commit yet") == true)
        #expect(judge.calls == 1)
        #expect(gh.count(["gh", "pr", "merge"]) == 0)

        let second = await refresh(setup.request(.refresh), gh, judge, setup)
        #expect(second.comment == .edited)
        #expect(gh.bodies.map(\.method) == ["POST", "PATCH"])
        #expect(gh.bodies.last?.body.contains("adds one constant in the garden module") == true)
        #expect(judge.calls == 1)

        let linesBefore = setup.log().count
        #expect(linesBefore >= 1)
        let third = await refresh(setup.request(.refresh), gh, judge, setup)
        #expect(third.comment == .unchanged)
        #expect(gh.writes == 2)
        #expect(setup.log().count == linesBefore)
        #expect(judge.calls == 1)
    }

    @Test("comment off makes no comment call") func commentOff() async throws {
        let setup = try Setup(riskComment: false)
        let gh = FakeGh(), judge = FakeJudge()
        let out = await refresh(setup.request(.refresh), gh, judge, setup)
        #expect(out.comment == .off)
        #expect(gh.commentCalls == 0)
        #expect(gh.writes == 0)
    }

    @Test("worktree on another head leaves importers unknown") func worktreeOnAnotherHead() async throws {
        let setup = try Setup()
        let gh = FakeGh(), judge = FakeJudge()
        gh.worktreeHead = otherHead
        _ = await refresh(setup.request(.refresh), gh, judge, setup)
        #expect(gh.count(["git", "grep"]) == 0)
        let body = try #require(gh.bodies.first?.body)
        let radiusRow = try #require(body.split(separator: "\n").first { $0.hasPrefix("| Blast radius |") })
        #expect(radiusRow.contains("unknown"))
        #expect(radiusRow.contains("medium"))
        #expect(setup.log().last?.rule.radius == .medium)
    }

    @Test("gate runs the judge and returns merge without merging") func gateRunsJudgeAndReturnsMerge() async throws {
        let setup = try Setup()
        let gh = FakeGh(), judge = FakeJudge()
        let out = await refresh(setup.request(.gate), gh, judge, setup)
        #expect(judge.calls == 1)
        #expect(out.action == .merge)
        #expect(out.eligible)
        #expect(out.head == head)
        #expect(out.cardText == "Auto-merged \(repoName)#7 at abc1234: two-way, small, all 1 checks green.")
        #expect(gh.count(["gh", "pr", "merge"]) == 0)
        #expect(!gh.commands.contains { $0.contains("merge") && $0.starts(with: ["gh", "pr"]) })
        let state = try riskJSONDecoder().decode(RiskState.self, from: Data(contentsOf: setup.dir.appendingPathComponent("risk-state.json")))
        #expect(state.judgeCache.count == 1)
    }

    @Test("skipping check gives Not eligible") func skippingCheck() async throws {
        let setup = try Setup()
        let gh = FakeGh(), judge = FakeJudge()
        gh.checks = #"[{"name":"build","bucket":"pass"},{"name":"deploy","bucket":"skipping"}]"#
        let out = await refresh(setup.request(.gate), gh, judge, setup)
        #expect(!out.eligible)
        #expect(out.decision == .notEligible)
        #expect(out.cardText.hasPrefix("Not eligible:"))
        #expect(out.cardText.contains("check deploy skipping"))
        #expect(out.action == .none)

        let single = await refresh(setup.request(.refresh, kind: .single), gh, judge, setup)
        #expect(single.decision == .notApplicable)
        #expect(!single.eligible)
    }

    @Test("unknown mergeable waits") func unknownMergeableWaits() async throws {
        let setup = try Setup()
        let gh = FakeGh(), judge = FakeJudge()
        gh.mergeable = "UNKNOWN"
        let waits = Waits()
        let out = await refresh(setup.request(.gate), gh, judge, setup, waits)
        #expect(out.decision == .eligibleWaiting)
        #expect(!out.eligible)
        #expect(out.action == .none)
        #expect(out.cardText.hasPrefix("Waiting:"))
        #expect(await waits.seconds.count == 2)
    }

    @Test("behind base updates the branch once") func behindBaseUpdatesOnce() async throws {
        let setup = try Setup()
        let gh = FakeGh(), judge = FakeJudge()
        gh.behind = "1\n"
        let first = await refresh(setup.request(.gate), gh, judge, setup)
        #expect(gh.count(["gh", "pr", "update-branch"]) == 1)
        #expect(gh.commands.contains(["gh", "pr", "update-branch", prURL]))
        #expect(first.action == .updatedBranch)
        #expect(first.cardText.hasPrefix("Waiting:"))

        let second = await refresh(setup.request(.gate), gh, judge, setup)
        #expect(gh.count(["gh", "pr", "update-branch"]) == 1)
        #expect(second.reasons.contains("behind base after one update"))
        #expect(second.action == .none)
        #expect(!second.eligible)
    }

    @Test("a PR that cannot be read is not eligible and writes nothing") func unreadablePR() async throws {
        let setup = try Setup()
        let gh = FakeGh(), judge = FakeJudge()
        var req = setup.request(.refresh)
        req.prURL = "https://example.com/acme/garden-api/pull/7"
        let out = await refresh(req, gh, judge, setup)
        #expect(out.decision == .notEligible)
        #expect(out.cardText.hasPrefix("Not eligible: could not read the PR ("))
        #expect(gh.writes == 0)
        #expect(judge.calls == 0)
    }

    @Test("CF-326 the refresh's English text is listed as machine-read") func machineRead() throws {
        let found = untranslatedSentences(in: try sourceLines("Sources/CherryCore/RiskRefresh.swift"), allow: "RiskRefresh")
        #expect(found == [], "\(found.joined(separator: "\n"))")
        let file = packageRoot.appendingPathComponent("Tests/CherryCoreTests/Fixtures/machine-read/RiskRefresh.txt")
        #expect(parseMachineRead(try String(contentsOf: file, encoding: .utf8)).missingReason == [])
    }
}
