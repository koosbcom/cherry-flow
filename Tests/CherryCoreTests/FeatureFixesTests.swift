import Foundation
import Testing
@testable import CherryCore

// Final-review fixes for New feature. Every sample is invented.

private let hour: TimeInterval = 3_600

private func card(_ ref: String, desc: String) -> CardDraft {
    CardDraft(ref: ref, title: "[Storefront] Step \(ref)", repo: "acme/storefront", desc: desc)
}

@Suite struct FeatureFixesTests {
    @Test("Fix 1 a failed verdict is kept on the plan as objections; a later pass clears them") func objectionsKept() {
        var d = FeatureDraft(id: "f", project: "Storefront", description: "Upload", at: ago(60))
        d.lock(now: ago(50))
        _ = d.apply(.plan(FeaturePlan(cards: [card("D1", desc: "Topic: Upload")])), revision: d.revision, now: ago(40))
        let findings = [RefuterVerdict.Finding(card: "D1", problem: "S2 has no test")]
        _ = d.apply(.verdict(RefuterVerdict(passed: false, findings: findings)), revision: d.revision, now: ago(30))
        #expect(d.plan?.objections == findings && d.phase == .check)
        // A new plan starts without them; the check that follows decides again.
        _ = d.apply(.plan(FeaturePlan(cards: [card("D1", desc: "Topic: Upload, fixed")])), revision: d.revision, now: ago(20))
        #expect(d.plan?.objections == [])
        _ = d.apply(.verdict(RefuterVerdict(passed: false, findings: findings)), revision: d.revision, now: ago(15))
        _ = d.apply(.verdict(RefuterVerdict(passed: true, findings: [])), revision: d.revision, now: ago(10))
        #expect(d.plan?.objections == [] && d.phase == .review)
    }

    @Test("Fix 1 a plan saved before objections existed still loads") func oldPlanLoads() throws {
        let plan = FeaturePlan(cards: [card("D1", desc: "x")], objections: [.init(problem: "p")])
        var object = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(plan)) as? [String: Any])
        #expect(object["objections"] != nil)
        object["objections"] = nil
        let old = try JSONDecoder().decode(FeaturePlan.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(old.objections.isEmpty && old.cards == plan.cards)
    }

    @Test("Fix 2 asking for changes gives the planner the current plan, his edits included, to keep") func revisionKeepsEdits() {
        let plan = FeaturePlan(cards: [card("D1", desc: "Topic: Upload\nHIS OWN EDIT to the goal"), card("D2", desc: "Topic: Upload\nPlanner text")])
        let r = plannerRevision(request: "Merge D2 into D1", plan: plan)
        #expect(r.contains("HIS OWN EDIT to the goal") && r.contains("Planner text") && r.contains("Merge D2 into D1"))
        #expect(r.contains("his edits included"))
        // Without a plan it reads as before.
        #expect(!plannerRevision(request: "Merge D2 into D1").contains("his edits included"))
    }

    @Test("Fix 8 calibration records a deliverable once, even when accepted again") func calibrationOnce() throws {
        var c = Calibration()
        let first = c.record(deliverable: "d1", repo: "acme/shop", estimated: hour, actual: 2 * hour)
        let again = c.record(deliverable: "d1", repo: "acme/shop", estimated: hour, actual: 2 * hour)
        let other = c.record(deliverable: "d2", repo: "acme/shop", estimated: hour, actual: 2 * hour)
        #expect(first && !again && other)
        #expect(c.ratios["acme/shop"] == [2, 2])
        let back = try JSONDecoder().decode(Calibration.self, from: JSONEncoder().encode(c))
        #expect(back == c)
        var copy = back
        let afterLoad = copy.record(deliverable: "d1", repo: "acme/shop", estimated: hour, actual: 3 * hour)
        #expect(!afterLoad)
        // A file written before the ids were kept still loads.
        let old = try JSONDecoder().decode(Calibration.self, from: Data(#"{"ratios":{"acme/shop":[1.5]}}"#.utf8))
        #expect(old.ratios == ["acme/shop": [1.5]] && old.recorded.isEmpty)
    }
}
