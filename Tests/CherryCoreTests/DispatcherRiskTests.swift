import Foundation
import Testing
@testable import CherryCore

// CF-381: the Node dispatcher's lib/riskHook.mjs behind RiskScorer. The Node hook's tests live on an unmerged branch, so these are
// named by behaviour. Repos, ids and texts are invented; acme/pilot is the auto-merge repo of flowConfig().

/// A scorer that answers what the test sets, and records each call.
final class FakeScorer: CallLog, RiskScorer, @unchecked Sendable {
    private var _verdict: (String) -> RiskVerdict = { RiskVerdict(head: $0, decision: "not-eligible", cardText: "Not eligible: something") }
    private var _gate = true, _targets: [RiskTarget] = []
    /// The verdict for a requested head.
    var verdict: (String) -> RiskVerdict { get { locked { _verdict } } set { locked { _verdict = newValue } } }
    var gateAnswer: Bool { get { locked { _gate } } set { locked { _gate = newValue } } }
    var targets: [RiskTarget] { locked { _targets } }

    func refresh(pr: String, head: String) async throws -> RiskVerdict { record("refresh", [pr, head]); return verdict(head) }
    func gate(pr: String, head: String) async throws -> Bool { record("gate", [pr, head]); return gateAnswer }
    func merged(pr: String) async { record("merged", [pr]) }
    func target(_ target: RiskTarget) { locked { _targets.append(target) } }

    func count(_ verb: String) -> Int { calls.filter { $0.hasPrefix(verb + " ") }.count }
}

private let headA = "aaaaaaa111", headB = "bbbbbbb222"

private func merge(_ head: String, cardText: String = "Auto-merged acme/pilot#7: small, all checks green.") -> RiskVerdict {
    RiskVerdict(head: head, decision: "eligible", action: "merge", cardText: cardText)
}

/// The pilot card up to its verifier's PASS, with the scorer attached from the start.
private func world(_ scorer: FakeScorer) throws -> FlowWorld {
    var w = try FlowWorld([pilot("c1")])
    w.engine.risk = scorer
    return w
}

private func toPass(_ w: inout FlowWorld) async {
    await w.tick(); w.reply("T1", "RESULT: PR \(pilotPR)"); await w.tick(); await w.tick()
    w.reply("T2", "VERDICT: PASS")
}

@Suite struct DispatcherRiskTests {
    // MARK: Acceptance

    @Test("risk merges only at the rated head, once")
    func mergesOnlyAtTheRatedHead() async throws {
        let scorer = FakeScorer()
        scorer.verdict = { merge($0) }
        var w = try world(scorer)
        await toPass(&w); await w.tick()
        #expect(w.merges == ["merge \(pilotPR) | \(headA) | squash"])
        #expect(scorer.calls.contains("gate \(pilotPR) | \(headA)"))
        #expect(scorer.count("merged") == 1)
        #expect(w.list("c1") == .done)
        #expect(w.comments("c1").last == "Dispatcher | Auto-merged acme/pilot#7: small, all checks green.")
        #expect(scorer.targets.last == RiskTarget(pr: pilotPR, card: "c1", kind: "task", allowed: true, worktree: "~/dev/pilot-dsp-c1", judge: "codex:gpt-x"))
    }

    @Test("risk: a rating of another head never merges; the new head is rated again")
    func newHeadIsRatedAgain() async throws {
        let scorer = FakeScorer()
        // cherry-risk read the PR before the last push landed: it rated B while the PR's head is A.
        scorer.verdict = { _ in merge(headB) }
        var w = try world(scorer)
        await toPass(&w); await w.tick()
        #expect(w.merges.isEmpty)
        #expect(scorer.count("gate") == 0, "a rating of another commit is never gated")
        #expect(w.list("c1") == .verifying, "it waits without asking the owner")
        let before = scorer.count("refresh")
        scorer.verdict = { merge($0) }
        await w.tick()
        #expect(scorer.count("refresh") > before, "the head is rated again at once, without the 5-minute wait")
        #expect(w.merges == ["merge \(pilotPR) | \(headA) | squash"])
    }

    @Test("risk: a head that moves after the rating is verified and rated again, without a merge")
    func movedHeadIsReverifiedAndRerated() async throws {
        let scorer = FakeScorer()
        scorer.verdict = { RiskVerdict(head: $0, decision: "not-eligible", cardText: "Not eligible: protected path") }
        var w = try world(scorer)
        await toPass(&w); await w.tick()
        #expect(w.record("c1")?.phase == .approval)
        #expect(w.comments("c1").last?.hasSuffix("\nNot eligible: protected path") == true)
        // The builder pushes B while the card waits for the owner.
        w.gh.info.headSha = headB
        scorer.verdict = { merge($0) }
        await w.tick()
        #expect(w.merges.isEmpty)
        #expect(w.record("c1")?.phase == .ci)
        await w.tick()
        #expect(w.record("c1")?.verifiedHead == headB)
        let verifier = try #require(w.record("c1")?.verifier)
        w.reply(verifier, "VERDICT: PASS"); await w.tick()
        #expect(scorer.calls.contains("refresh \(pilotPR) | \(headB)"))
        #expect(w.merges == ["merge \(pilotPR) | \(headB) | squash"], "merged only at the head rated and verified")
    }

    @Test("risk: cherry-risk missing logs one line and merges by the auto-merge rules")
    func missingBinaryFallsBackToTheRules() async throws {
        var w = try FlowWorld([pilot("c1")])
        let runner = RecordingRunner()
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("cf381-\(UUID().uuidString)/cherry-risk")
        w.engine.attachRisk(binary: missing, dir: FileManager.default.temporaryDirectory, runner: runner)
        #expect(w.engine.risk == nil)
        await toPass(&w); await w.tick()
        #expect(w.merges == ["merge \(pilotPR) | \(headA) | squash"], "acme/pilot is level A with autoMerge")
        #expect(w.list("c1") == .done)
        let lines = w.sink.events.filter { ($0.warn ?? "").contains("cherry-risk not found") }
        #expect(lines.count == 1)
        #expect(lines.first?.warn == "cherry-risk not found at \(missing.path); merging by dispatcher.json's auto-merge rules")
        #expect(runner.commands.isEmpty)
    }

    // MARK: The Node hook's other cases

    @Test("risk: eligible-waiting stays quiet, rates at most every 5 minutes, then asks")
    func waitingStaysQuietThenAsks() async throws {
        let scorer = FakeScorer()
        scorer.verdict = { RiskVerdict(head: $0, decision: "eligible-waiting", cardText: "Waiting: checks running") }
        var w = try world(scorer)
        await toPass(&w)
        let before = w.comments("c1").count
        await w.tick()
        let rated = scorer.count("refresh")
        await w.tick(); await w.tick()
        #expect(scorer.count("refresh") == rated, "no new rating inside 5 minutes on the same head")
        for _ in 0..<5 { w.clock.advance(5); await w.tick() }
        #expect(w.comments("c1").count == before, "six quiet waits")
        #expect(w.record("c1")?.phase == .verifying)
        w.clock.advance(5); await w.tick()
        #expect(w.record("c1")?.phase == .approval)
        #expect(w.comments("c1").last?.hasSuffix("\nWaiting: checks running") == true)
        #expect(w.merges.isEmpty)
        #expect(scorer.count("gate") == 0)
    }

    @Test("risk: a refused gate asks the owner and is not called again on the same rating")
    func refusedGateAsksOnce() async throws {
        let scorer = FakeScorer()
        scorer.verdict = { merge($0, cardText: "Not eligible: two-way door unclear") }
        scorer.gateAnswer = false
        var w = try world(scorer)
        await toPass(&w); await w.tick()
        #expect(w.record("c1")?.phase == .approval)
        #expect(w.comments("c1").last?.hasSuffix("\nNot eligible: two-way door unclear") == true)
        await w.tick(); await w.tick()
        #expect(scorer.count("gate") == 1)
        #expect(w.merges.isEmpty)
    }

    @Test("risk: a merge GitHub refuses rates the PR again and never retries")
    func refusedMergeIsNotRetried() async throws {
        let scorer = FakeScorer()
        scorer.verdict = { merge($0) }
        var w = try FlowWorld([pilot("c1")])
        let gh = RefusingGitHub(w.gh)
        w.engine = try DispatcherEngine(board: w.board, t3: w.t3, gh: gh, access: w.access, config: flowConfig(), state: w.store,
                                        prompts: DispatcherPromptBook(), clock: w.clock, log: { [sink = w.sink] in sink.add($0) })
        w.engine.risk = scorer
        await toPass(&w); await w.tick()
        #expect(gh.tries == 1)
        #expect(w.record("c1")?.phase == .approval)
        #expect(w.comments("c1").last?.contains("Not eligible: merge refused by GitHub (HTTP 409: Head branch was modified.); head aaaaaaa no longer the rated commit") == true)
        #expect(scorer.calls.suffix(2) == ["gate \(pilotPR) | \(headA)", "refresh \(pilotPR) | \(headA)"])
        #expect(scorer.count("merged") == 0)
    }

    @Test("risk: an updated branch says so and waits")
    func updatedBranchWaits() async throws {
        let scorer = FakeScorer()
        scorer.verdict = { RiskVerdict(head: $0, decision: "eligible-waiting", action: "updatedBranch", cardText: "Waiting: branch updated") }
        var w = try world(scorer)
        await toPass(&w); await w.tick()
        #expect(w.comments("c1").last == "Dispatcher | Branch updated from the base for auto-merge; re-verifying the new head.")
        #expect(w.merges.isEmpty)
        #expect(w.record("c1")?.phase == .verifying)
    }

    @Test("risk: the tick rates each open PR at most every 5 minutes, sooner on a new verified head")
    func tickRefreshCadence() async throws {
        let scorer = FakeScorer()
        scorer.verdict = { RiskVerdict(head: $0, decision: "eligible-waiting") }
        var w = try world(scorer)
        await w.tick(); w.reply("T1", "RESULT: PR \(pilotPR)"); await w.tick()
        #expect(scorer.count("refresh") == 0, "no PR yet when the tick starts")
        await w.tick()
        #expect(scorer.count("refresh") == 1)
        await w.tick(); w.clock.advance(4); await w.tick()
        #expect(scorer.count("refresh") == 2, "a new verified head is rated at once")
        w.clock.advance(5); await w.tick()
        #expect(scorer.count("refresh") == 3)
    }

    @Test("risk: dry runs never call cherry-risk")
    func dryRunSkipsTheScorer() async throws {
        var c = flowConfig(); c.mode = .shadow
        let scorer = FakeScorer()
        var w = try FlowWorld([pilot("c1")], config: c)
        w.engine.risk = scorer
        await w.tick(); await w.tick()
        #expect(scorer.calls.isEmpty)
    }

    // MARK: CherryRiskCLI

    @Test("risk CLI: refresh and gate pass the card context; gate is true only for merge at the asked head")
    func cliArguments() async throws {
        let bin = URL(fileURLWithPath: "/apps/Cherry Flow.app/Contents/MacOS/cherry-risk"), dir = URL(fileURLWithPath: "/tmp/dsp")
        let runner = RecordingRunner()
        let cli = CherryRiskCLI(binary: bin, dir: dir, runner: runner)
        cli.target(RiskTarget(pr: pilotPR, card: "c1", kind: "feature", allowed: true, worktree: "/w/pilot-dsp-c1", judge: "codex:gpt-x"))
        runner.answer = #"{"decision":"eligible","action":"merge","head":"aaaaaaa111","cardText":"ok"}"#
        let v = try await cli.refresh(pr: pilotPR, head: headA)
        #expect(v == RiskVerdict(head: headA, decision: "eligible", action: "merge", cardText: "ok"))
        #expect(runner.commands.last == [bin.path, "refresh", "--dir", "/tmp/dsp", "--card", "c1", "--pr", pilotPR, "--kind", "feature",
                                         "--judge", "codex:gpt-x", "--fallback-judge", "claude:claude-sonnet-5-5",
                                         "--worktree", "/w/pilot-dsp-c1", "--verified-head", headA])
        #expect(try await cli.gate(pr: pilotPR, head: headA))
        #expect(runner.commands.last?.suffix(2) == ["--allowed", "true"])
        #expect(!(try await cli.gate(pr: pilotPR, head: headB)), "a merge for another head is a no")
        runner.answer = #"{"decision":"not-eligible","head":"aaaaaaa111","cardText":"no"}"#
        #expect(!(try await cli.gate(pr: pilotPR, head: headA)))
    }

    @Test("risk CLI: merged names the gated head; errors carry cherry-risk's text")
    func cliMergedAndErrors() async throws {
        let bin = URL(fileURLWithPath: "/bin/cherry-risk"), dir = URL(fileURLWithPath: "/tmp/dsp")
        let runner = RecordingRunner()
        let cli = CherryRiskCLI(binary: bin, dir: dir, runner: runner)
        cli.target(RiskTarget(pr: pilotPR, card: "c1"))
        await cli.merged(pr: pilotPR)
        #expect(runner.commands.isEmpty, "nothing gated, nothing to report")
        runner.answer = #"{"action":"merge","head":"aaaaaaa111"}"#
        _ = try await cli.gate(pr: pilotPR, head: headA)
        await cli.merged(pr: pilotPR)
        #expect(runner.commands.last == [bin.path, "merged", "--dir", "/tmp/dsp", "--card", "c1", "--pr", pilotPR,
                                         "--head", headA, "--merge-sha", headA])
        runner.answer = #"{"error":"gh: not logged in"}"#; runner.status = 1
        await #expect(throws: RiskScorerError.failed("cherry-risk refresh failed: gh: not logged in")) {
            _ = try await cli.refresh(pr: pilotPR, head: headA)
        }
        #expect(CherryRiskCLI.installed(binary: URL(fileURLWithPath: "/nonexistent/cherry-risk"), dir: dir, runner: runner) == nil)
    }
}

/// Answers every command with the same output.
final class RecordingRunner: CommandRunner, @unchecked Sendable {
    private let lock = NSLock()
    private var _commands: [[String]] = [], _answer = "{}", _status: Int32 = 0
    var commands: [[String]] { lock.withLock { _commands } }
    var answer: String { get { lock.withLock { _answer } } set { lock.withLock { _answer = newValue } } }
    var status: Int32 { get { lock.withLock { _status } } set { lock.withLock { _status = newValue } } }
    func run(_ args: [String], in dir: URL) -> CommandResult {
        lock.withLock { _commands.append(args) }
        return CommandResult(status: status, out: answer + "\n", err: "")
    }
}

/// GitHub that refuses every merge the way a moved head does.
final class RefusingGitHub: GitHubPRs, @unchecked Sendable {
    let base: FakeGitHub
    private let lock = NSLock()
    private var _tries = 0
    var tries: Int { lock.withLock { _tries } }
    init(_ base: FakeGitHub) { self.base = base }
    func pr(_ url: String) async throws -> PRInfo { try await base.pr(url) }
    func checks(_ url: String, requiredOnly: Bool) async throws -> [PRCheck] { try await base.checks(url, requiredOnly: requiredOnly) }
    func merge(_ url: String, head: String, method: MergeMethod) async throws {
        lock.withLock { _tries += 1 }
        throw RiskScorerError.failed("HTTP 409: Head branch was modified.\nReview and try the merge again.")
    }
    func reviews(_ url: String) async throws -> PRReviews { try await base.reviews(url) }
    func rerunFailed(_ url: String) async throws -> Int { try await base.rerunFailed(url) }
}
