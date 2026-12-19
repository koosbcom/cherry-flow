import Foundation
import Testing
@testable import CherryCore

// CF-320: the auto-merge gate. Two-way, small, strictly green checks and the rated head, or every reason why not.
@Suite struct RiskGateTests {
    let head = "abc1234"

    func evaluation(radius: Radius = .small, door: Door = .twoWay, judge: JudgeStatus = .ok(JudgeVerdict(blastRadius: .small, door: .twoWay, why: "small change")),
                    hardBlocks: [String] = [], nonTestLines: Int = 40) -> RiskEvaluation {
        let rating = RiskRating(radius: Rated(radius, why: ["one runtime file"]), door: Rated(door, why: ["no schema change"]))
        return RiskEvaluation(repo: "acme/widgets", pr: 7, head: head, base: "main",
                              signals: RiskSignals(hardBlocks: hardBlocks, effort: DiffEffort(nonTestLines: nonTestLines, files: 1)),
                              importers: ImporterCount(direct: 1, total: 2, method: .graph), rule: rating, judge: judge, final: rating,
                              mergeReaches: .nothing, autoMerge: .off)
    }

    let greenChecks = [PRCheck(name: "build", bucket: .pass), PRCheck(name: "lint", bucket: .pass), PRCheck(name: "test", bucket: .pass)]

    func context(_ change: (inout RiskGateContext) -> Void = { _ in }) -> RiskGateContext {
        var c = RiskGateContext(autoMerge: true, allowed: true, lockReason: nil, pause: nil, resumedAt: nil, kind: .task, isDraft: false,
                                prHead: head, verifiedHead: head, checks: greenChecks, required: ["build", "test"], behindBy: 0,
                                mergeable: true, branchUpdatedFor: nil)
        change(&c)
        return c
    }

    @Test("eligible PR merges at the rated head") func eligible() {
        let r = riskEligibility(evaluation(), context())
        #expect(r.action == .merge(head))
        #expect(r.reasons == [])
        #expect(r.row == .eligible(missing: []))
    }

    @Test("skipping check is not green") func skipping() {
        let checks = [PRCheck(name: "build", bucket: .pass), PRCheck(name: "lint", bucket: .skipping), PRCheck(name: "test", bucket: .pass)]
        let r = riskEligibility(evaluation(), context { $0.checks = checks })
        #expect(r.decision == .notEligible)
        #expect(r.reasons.contains("check lint skipping"))
        #expect(r.action == RiskGateAction.none)
        #expect(strictGreen(checks: checks, required: []).green == false)
        let missing = strictGreen(checks: [PRCheck(name: "build", bucket: .pass)], required: ["test"])
        #expect(missing.green == false && missing.why == ["required check test missing"])
        let pending = strictGreen(checks: [PRCheck(name: "test", bucket: .pending)], required: ["test"])
        #expect(pending.why == ["check test pending"])
        let green = strictGreen(checks: greenChecks, required: ["build"])
        #expect(green.green && green.why == [])
    }

    @Test("zero checks is not green") func zeroChecks() {
        #expect(strictGreen(checks: [], required: []).why == ["no CI checks"])
        let r = riskEligibility(evaluation(), context { $0.checks = []; $0.required = [] })
        #expect(r.decision == .notEligible)
        #expect(r.reasons.contains("no CI checks"))
    }

    @Test("hard block names ci") func hardBlock() {
        let r = riskEligibility(evaluation(hardBlocks: ["ci: .github/workflows/ci.yml"]), context())
        #expect(r.decision == .notEligible)
        #expect(r.reasons.contains { $0.hasPrefix("ci:") })
        #expect(r.action == RiskGateAction.none)
    }

    @Test("every refusal reason comes at once") func allReasons() {
        let r = riskEligibility(evaluation(radius: .medium, door: .oneWay, nonTestLines: 401),
                                context { $0.isDraft = true; $0.prHead = "def5678"; $0.checks = [] })
        #expect(r.decision == .notEligible)
        #expect(r.reasons.contains("PR is a draft"))
        #expect(r.reasons.contains("head moved after rating"))
        #expect(r.reasons.contains { $0.hasPrefix("door ") })
        #expect(r.reasons.contains { $0.hasPrefix("blast radius ") })
        #expect(r.reasons.contains("non-test diff 401 lines > 400"))
        #expect(r.reasons.contains("no CI checks"))
        #expect(r.row == .notEligible(r.reasons))
        let verified = riskEligibility(evaluation(), context { $0.verifiedHead = "def5678" })
        #expect(verified.reasons == ["head moved after rating"])
    }

    @Test("pending judge waits") func pendingJudge() {
        let r = riskEligibility(evaluation(judge: .pending), context())
        #expect(r.decision == .eligibleWaiting)
        #expect(r.action == RiskGateAction.none)
        #expect(r.reasons == ["waiting for the AI judge"])
    }

    @Test("failed judge blocks") func failedJudge() {
        let r = riskEligibility(evaluation(judge: .failed("answer is not valid JSON")), context())
        #expect(r.decision == .notEligible)
        #expect(r.reasons.contains { $0.hasPrefix("AI judge failed") })
        let partial = riskEligibility(evaluation(judge: .partial), context())
        #expect(partial.decision == .notEligible)
        #expect(partial.reasons.contains("AI judge saw a partial diff"))
    }

    @Test("unknown mergeable waits") func unknownMergeable() {
        let r = riskEligibility(evaluation(), context { $0.mergeable = nil })
        #expect(r.decision == .eligibleWaiting)
        #expect(r.action == RiskGateAction.none)
        #expect(r.reasons == ["GitHub is still computing mergeability"])
    }

    @Test("conflicts with base is a refusal, not a send-back") func conflicts() {
        let r = riskEligibility(evaluation(), context { $0.mergeable = false })
        #expect(r.decision == .notEligible)
        #expect(r.reasons.contains("conflicts with base"))
        #expect(r.action == RiskGateAction.none)
    }

    @Test("behind base updates once") func behind() {
        let first = riskEligibility(evaluation(), context { $0.behindBy = 2 })
        #expect(first.action == .updateBranch)
        #expect(first.decision == .eligibleWaiting)
        let again = riskEligibility(evaluation(), context { $0.behindBy = 2; $0.branchUpdatedFor = head })
        #expect(again.decision == .notEligible)
        #expect(again.reasons == ["behind base after one update"])
        #expect(again.action == RiskGateAction.none)
    }

    @Test("single PR is not for auto-merge") func single() {
        let r = riskEligibility(evaluation(), context { $0.kind = .single })
        #expect(r.decision == .notApplicable)
        #expect(r.reasons == ["Not for this PR (single PR)"])
        #expect(r.row == .notForThisPR(.single))
        #expect(r.action == RiskGateAction.none)
    }

    @Test("off, locked and paused") func offLockedPaused() {
        let off = riskEligibility(evaluation(), context { $0.autoMerge = false })
        #expect(off.decision == .off && off.reasons == ["Off for this repo"] && off.row == .off)

        let locked = riskEligibility(evaluation(), context { $0.lockReason = "Only the owner's sandbox repo may auto-merge" })
        #expect(locked.decision == .notEligible)
        #expect(locked.reasons == ["Only the owner's sandbox repo may auto-merge"])
        let notAllowed = riskEligibility(evaluation(), context { $0.allowed = false })
        #expect(notAllowed.decision == .notEligible && !notAllowed.reasons.isEmpty)

        let pause = RiskPause(at: noon, pr: 5, revertPr: 6)
        let paused = riskEligibility(evaluation(), context { $0.pause = pause })
        #expect(paused.decision == .paused && paused.row == .paused(revertPr: 6) && paused.action == RiskGateAction.none)
        let resumed = riskEligibility(evaluation(), context { $0.pause = pause; $0.resumedAt = noon.addingTimeInterval(60) })
        #expect(resumed.action == .merge(head))
    }

    @Test("CF-320 the gate's English reasons are listed as machine-read") func machineRead() throws {
        let found = untranslatedSentences(in: try sourceLines("Sources/CherryCore/RiskGate.swift"), allow: "RiskGate")
        #expect(found == [], "\(found.joined(separator: "\n"))")
        let file = packageRoot.appendingPathComponent("Tests/CherryCoreTests/Fixtures/machine-read/RiskGate.txt")
        #expect(parseMachineRead(try String(contentsOf: file, encoding: .utf8)).missingReason == [])
    }
}
