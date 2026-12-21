import Foundation
import Testing
@testable import CherryCore

@Suite struct FeatureProgressTests {
    func states(_ rows: [PlanStepRow]) -> [PlanStepRow.State] { rows.map(\.state) }

    // MARK: The checklist while the plan is made

    @Test func pendingCorrectionSurvivesReopeningTheDraft() throws {
        var draft = FeatureDraft(id: "draft-check", project: "Shop", description: "Keep carts", at: noon)
        draft.phase = .cards
        draft.locked = true
        draft.plan = FeaturePlan(cards: [.init(ref: "D1", title: "Keep carts", repo: "example/shop", desc: "Keep the existing plan.")])
        let findings = [RefuterVerdict.Finding(card: "D1", problem: "Cover a returning shopper.")]
        draft.verification = FeatureVerification(round: 2, correction: .init(findings: findings, displayedFindings: findings))
        var restored = try JSONDecoder().decode(FeatureDraft.self, from: JSONEncoder().encode(draft))
        #expect(restored == draft)
        let unlocked = restored.unlock(now: noon)
        #expect(unlocked)
        #expect(restored.verification == nil)
    }

    @Test("UI2.4 the checklist names four steps in order") func fourSteps() {
        let rows = planChecklist(phase: .research, current: .research, working: true, failed: false, round: 0)
        #expect(rows.map(\.step) == [.research, .cards, .check, .estimate])
        #expect(rows.map(\.title) == ["Researching current practice", "Writing the cards", "Checking the plan", "Estimating"])
    }

    @Test("UI2.4 steps before the active one are done, after it pending") func activeStep() {
        #expect(states(planChecklist(phase: .research, current: .research, working: true, failed: false, round: 0)) == [.active, .pending, .pending, .pending])
        #expect(states(planChecklist(phase: .cards, current: .cards, working: true, failed: false, round: 0)) == [.done, .active, .pending, .pending])
        #expect(states(planChecklist(phase: .check, current: .check, working: true, failed: false, round: 1)) == [.done, .done, .active, .pending])
        #expect(states(planChecklist(phase: .check, current: .estimate, working: true, failed: false, round: 2)) == [.done, .done, .done, .active])
    }

    @Test("UI2.4 the check names its round once it has one") func checkRound() {
        #expect(planChecklist(phase: .check, current: .check, working: true, failed: false, round: 2)[2].title == "Checking the plan (round 2)")
        #expect(planChecklist(phase: .check, current: .check, working: true, failed: false, round: 1)[2].title == "Checking the plan (round 1)")
    }

    @Test("UI2.4 a failed step is marked failed, the rest keep their place") func failedStep() {
        #expect(states(planChecklist(phase: .cards, current: .cards, working: false, failed: true, round: 0)) == [.done, .failed, .pending, .pending])
    }

    @Test("UI2.4 a step nobody works on, without a failure, waits") func stoppedStep() {
        #expect(states(planChecklist(phase: .check, current: .check, working: false, failed: false, round: 1)) == [.done, .done, .pending, .pending])
    }

    @Test("UI2.4 without a known step the phase says where it stands") func fromPhase() {
        #expect(states(planChecklist(phase: .research, current: nil, working: false, failed: false, round: 0)) == [.pending, .pending, .pending, .pending])
        #expect(states(planChecklist(phase: .cards, current: nil, working: false, failed: true, round: 0)) == [.done, .failed, .pending, .pending])
        #expect(states(planChecklist(phase: .review, current: nil, working: false, failed: false, round: 0)) == [.done, .done, .done, .done])
        #expect(states(planChecklist(phase: .deliverable, current: nil, working: false, failed: false, round: 0)) == [.pending, .pending, .pending, .pending])
    }

    @Test("UI2.4 a plan in review is all done even if an older step is remembered") func reviewDone() {
        #expect(states(planChecklist(phase: .review, current: .estimate, working: false, failed: false, round: 2)) == [.done, .done, .done, .done])
    }

    // MARK: The estimate in words

    let hour: TimeInterval = 3_600

    @Test("UI2.5 the estimate reads likely, 85% sure by, and the sample") func estimateWords() {
        let e = FeatureEstimate(total: Range85(p50: 6 * hour, p85: 9 * hour), agents: 4 * hour, you: 2 * hour, perCard: [:], criticalPath: [], sample: 14, lowConfidence: false)
        #expect(estimateSentence(e) == "Likely 6 h · 85% sure by 9 h · from 14 past cards")
    }

    @Test("UI2.5 low confidence is said, and one past card is singular") func estimateLowConfidence() {
        let e = FeatureEstimate(total: Range85(p50: 1.5 * hour, p85: 12.4 * hour), agents: hour, you: 0.5 * hour, perCard: [:], criticalPath: [], sample: 1, lowConfidence: true)
        #expect(estimateSentence(e) == "Likely 1.5 h · 85% sure by 12 h · from 1 past card · low confidence")
    }

    @Test("UI2.5 hours in the estimate keep one decimal under ten, without a trailing .0") func hourWords() {
        #expect(hoursText(6 * hour) == "6")
        #expect(hoursText(0.25 * hour) == "0.3")
        #expect(hoursText(9.96 * hour) == "10")
        #expect(hoursText(23.6 * hour) == "24")
    }

    // MARK: Notifications

    @Test("UI2.4 a plan ready for review has its own notification kind, with the decision sound") func planAlert() {
        let a = Alert(id: "plan-x", kind: .plan, title: "Saved carts is ready for review", body: "5 cards", card: "x")
        #expect(Alert.Kind(rawValue: "plan") == .plan)
        #expect(attentionCue(for: a) == .decision)
    }

    // MARK: Back to the deliverable

    func planned(_ phase: FeaturePhase) -> FeatureDraft {
        var d = FeatureDraft(project: "Storefront", description: "Saved carts", at: Date(timeIntervalSince1970: 0))
        d.deliverable.feature = "Saved carts"
        d.lock(now: Date(timeIntervalSince1970: 1))
        d.plan = FeaturePlan(cards: [CardDraft(ref: "D1", title: "[Storefront] One", repo: "acme/shop", desc: "")], research: [ResearchNote(text: "A note")])
        d.estimate = FeatureEstimate(total: Range85(p50: hour, p85: 2 * hour), agents: hour, you: 0, perCard: [:], criticalPath: [], sample: 3, lowConfidence: false)
        d.phase = phase
        return d
    }

    @Test("UI2.5 back to the deliverable unlocks the draft, drops the plan and the estimate, and stops replies on the way") func unlock() {
        var d = planned(.review)
        let before = d.revision
        let unlocked = d.unlock(now: Date(timeIntervalSince1970: 50))
        #expect(unlocked)
        #expect(!d.locked)
        #expect(d.phase == .deliverable)
        #expect(d.plan == nil)
        #expect(d.estimate == nil)
        #expect(d.revision > before)
        #expect(d.touchedAt == Date(timeIntervalSince1970: 50))
        #expect(d.deliverable.feature == "Saved carts")
    }

    @Test("UI2.5 back to the deliverable is refused before the lock and once created") func unlockRefused() {
        var open = FeatureDraft(project: "Storefront", description: "Saved carts", at: Date())
        let early = open.unlock(now: Date())
        var created = planned(.created)
        let late = created.unlock(now: Date())
        #expect(!early && !late)
        #expect(created.locked && created.plan != nil)
    }
}
