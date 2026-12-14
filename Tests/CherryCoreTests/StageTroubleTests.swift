import Foundation
import Testing
@testable import CherryCore

// Step 12c: a stage approved on its card counts as approved; a stage card that asks something else, or stopped, is named as
// stuck instead of looking like it is on its way (a feature whose local stage was approved on its card and whose prod card was parked).

private let settings = ProjectSettings(stages: [.local, .prod], prodName: "production")
private let scenarios = [AcceptanceScenario(id: "S1", text: "Same as the Mac: move and comment")]

/// Local CF-14 and prod CF-16, dev off.
private func book() -> DeliverableBook {
    var choices = defaultStageChoices(settings)
    choices[1] = StageChoice(kind: .dev, on: false, reason: "not chosen")
    let draft = DeliverableDraft(feature: "iPad", name: "Cherry Flow for iPad", promise: "All three", scenarios: scenarios, steps: "Tailscale on Mac and iPad", stages: choices)
    let d = Deliverable(draft: draft, project: "Cherry Flow", rollout: nil, estimate: nil, at: noon, stageCards: [.local: "CF-14", .prod: "CF-16"], settings: settings)
    var b = DeliverableBook(); _ = b.save(d, board: [], dispatcher: DispatcherData()); return b
}
private func board(_ stages: [String: (CardStage, Bool)]) -> [FeatureCard] {
    stages.sorted { $0.key < $1.key }.map { id, s in
        FeatureCard(id: id, project: "Cherry Flow", feature: "iPad", seen: SeenCard(title: id, shortLink: id, stage: s.0, started: s.1))
    }
}
private func dispatcher(_ cards: [String: (Phase, String?)]) -> DispatcherData {
    DispatcherData(cards: Dictionary(uniqueKeysWithValues: cards.map { id, s in (id, CardState(shortLink: id, phase: s.0, resumeTo: s.1)) }))
}

@Suite struct StageTroubleTests {
    @Test("a stage card done without an approval in the app counts as approved, and the preview moves to the next stage") func approvedOnCard() {
        var b = book()
        _ = b.look(board(["CF-14": (.done, true), "CF-15": (.done, true), "CF-16": (.resting, false)]), dispatcher: DispatcherData())
        let d = b.deliverables[0], local = d.stages[0]
        #expect(local.decided == nil)
        #expect(d.passed(local))
        #expect(d.approvedOnCard(local))
        #expect(testPlan(d, note: nil).phase == .preview(place: "in production"))
    }

    @Test("prod waiting for his approval after local was approved on its card opens the panel") func prodAfterCardApproval() {
        var b = book()
        _ = b.look(board(["CF-14": (.done, true), "CF-16": (.needsYou, true)]), dispatcher: dispatcher(["CF-16": (.asking, "stage")]))
        let d = b.deliverables[0]
        #expect(d.awaiting?.kind == .prod)
        #expect(testPlan(d, note: nil).phase == .testing)
        #expect(d.stuck == nil)
    }

    @Test("a stage card asking something other than his approval is stuck with a question, not a test") func question() {
        var b = book()
        _ = b.look(board(["CF-14": (.done, true), "CF-16": (.needsYou, true)]), dispatcher: dispatcher(["CF-16": (.asking, "building")]))
        let d = b.deliverables[0]
        #expect(d.awaiting == nil)
        #expect(d.stuck?.stage.kind == .prod && d.stuck?.trouble == .question)
        #expect(d.hints.contains("The production stage has a question for you. Open its card to answer it."))
        #expect(testPlan(d, note: nil).phase == .preview(place: "in production"))
    }

    @Test("a stage card the dispatcher stopped is stuck, and says so") func stopped() {
        var b = book()
        _ = b.look(board(["CF-14": (.done, true), "CF-16": (.resting, true)]), dispatcher: dispatcher(["CF-16": (.stopped, nil)]))
        let d = b.deliverables[0]
        #expect(d.stuck?.trouble == .stopped)
        #expect(d.hints.contains("The production stage stopped. Open its card to see why; move it to Ready to start it again."))
    }

    @Test("the last stage approved on its card accepts the deliverable, at the time the card was done") func lastOnCard() {
        var b = book()
        let done = Date(timeIntervalSince1970: 1_797_000_000)
        var data = dispatcher(["CF-16": (.done, nil)]); data.cards["CF-16"]?.doneAt = done
        _ = b.look(board(["CF-14": (.done, true), "CF-16": (.done, true)]), dispatcher: data)
        #expect(b.deliverables[0].status == .accepted)
        #expect(b.deliverables[0].acceptedAt == done)
    }

    @Test("without the dispatcher's word, a stage card that needs him is still his approval (as before)") func noDispatcherData() {
        var b = book()
        _ = b.look(board(["CF-14": (.needsYou, true), "CF-16": (.resting, false)]), dispatcher: DispatcherData())
        #expect(b.deliverables[0].awaiting?.kind == .local)
        #expect(b.deliverables[0].stuck == nil)
    }
}

@Suite struct ProdPinsTextTests {
    @Test("the prod stage card says that after a local stage the promote merge commits are the approved pins") func prodText() {
        var choices = defaultStageChoices(settings); choices[1] = StageChoice(kind: .dev, on: false, reason: "not chosen")
        let draft = DeliverableDraft(feature: "iPad", name: "iPad", promise: "x", scenarios: scenarios, stages: choices)
        let plan = withStages(FeaturePlan(cards: [CardDraft(ref: "D1", title: "[Cherry Flow] Build it", repo: "acme/app", desc: "Repo: acme/app\nDepends on: none", isEndToEnd: true)]),
                              deliverable: draft, project: "Cherry Flow", settings: settings)
        let prod = plan.cards.first { $0.stage == .prod }
        #expect(prod?.desc.contains("after a local stage, the merge commits of its promote pull requests") == true)
    }
}
