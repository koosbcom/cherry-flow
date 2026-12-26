import Foundation
import Testing
@testable import CherryCore

// CF-586: the planner's user flow travels with the plan through the draft, its revisions and the stage cards.

private func flow(_ end: String) -> UserFlow {
    UserFlow(nodes: [
        .init(id: "n1", kind: .start, label: "Opens the shop", detail: "The visitor lands on the plans page."),
        .init(id: "n2", kind: .task, label: "Picks a plan", detail: "Chooses the basic or the full plan."),
        .init(id: "n3", kind: .end, label: end, detail: "The plan starts."),
    ], edges: [.init(from: "n1", to: "n2"), .init(from: "n2", to: "n3")])
}

private func card(_ ref: String, e2e: Bool = false, deps: [String] = []) -> CardDraft {
    let line = deps.isEmpty ? "none" : deps.map { "\($0) {{\($0)}}" }.joined(separator: ", ")
    return CardDraft(ref: ref, title: "[Exemplo] Card \(ref)", repo: "acme/shop", desc: "Topic: Plans\nType: build\nRepo: acme/shop\nDepends on: \(line)\n",
                     dependsOn: deps, scenarios: ["S1"], isEndToEnd: e2e)
}

private func cardsJSON(_ refs: [String]) -> String {
    refs.map { #"{"ref":"\#($0)","title":"[Exemplo] Card \#($0)","repo":"acme/shop","desc":"Topic: Plans","scenarios":["S1"],"size":"small"}"# }.joined(separator: ",")
}

private func reply(_ json: String) -> String { "Revised.\n\(replyStart)\n\(json)\n\(replyEnd)\n" }

private func revised(_ refs: [String], flow: String? = nil) throws -> FeaturePlan {
    let extra = flow.map { #","userFlow":\#($0)"# } ?? ""
    let json = #"{"kind":"plan","cards":[\#(cardsJSON(refs))],"checkChanges":["Split D1"]\#(extra)}"#
    guard case let .success(.plan(p)) = parseFeatureReply(reply(json), expecting: FeatureReplyKind.plan) else { throw ReplyProblem("not a plan") }
    return p
}

private func lockedDraft() -> FeatureDraft {
    var d = FeatureDraft(id: "f", project: "Exemplo", description: "Plans", at: noon)
    d.deliverable = DeliverableDraft(feature: "Plans", name: "Plans", promise: "Visitors pick a plan.",
                                     scenarios: [AcceptanceScenario(id: "S1", text: "I pick a plan, I see it active")])
    d.lock(now: noon)
    return d
}

@Suite struct PlanUserFlowDraftTests {
    @Test("revision keeps userFlow") func revisionKeepsUserFlow() throws {
        var d = lockedDraft()
        let first = flow("Plan active")
        let took = d.apply(.plan(FeaturePlan(cards: [card("D1")], userFlow: first)), revision: d.revision, now: ago(10))
        #expect(took)
        let next = try revised(["D1", "D2"])
        #expect(next.userFlow == nil)
        let tookNext = d.apply(.plan(next), revision: d.revision, now: ago(5))
        #expect(tookNext)
        #expect(d.plan?.userFlow == first)
        #expect(d.plan?.cards.map(\.ref) == ["D1", "D2"])
    }

    @Test("revision replaces userFlow") func revisionReplacesUserFlow() throws {
        var d = lockedDraft()
        _ = d.apply(.plan(FeaturePlan(cards: [card("D1")], userFlow: flow("Plan active"))), revision: d.revision, now: ago(10))
        let other = #"{"nodes":[{"id":"a","kind":"start","label":"Opens the shop","detail":"Lands on the page."},{"id":"b","kind":"end","label":"Leaves","detail":"Closes the tab."}],"edges":[{"from":"a","to":"b"}]}"#
        let next = try revised(["D1"], flow: other)
        #expect(next.userFlow != nil)
        _ = d.apply(.plan(next), revision: d.revision, now: ago(5))
        #expect(d.plan?.userFlow == next.userFlow)
        #expect(d.plan?.userFlow?.nodes.map(\.id) == ["a", "b"])
    }

    @Test("withStages keeps userFlow") func withStagesKeepsUserFlow() {
        var d = lockedDraft()
        d.deliverable.stages = StageKind.allCases.map { StageChoice(kind: $0, on: [.local, .prod].contains($0), reason: [.local, .prod].contains($0) ? nil : "not needed") }
        let first = flow("Plan active")
        _ = d.apply(.plan(FeaturePlan(cards: [card("D1"), card("D2", e2e: true, deps: ["D1"])], userFlow: first)), revision: d.revision, now: ago(10))
        let staged = withStages(d.plan!, deliverable: d.deliverable, project: "Exemplo", settings: ProjectSettings(stages: [.local, .prod]))
        #expect(staged.cards.contains { $0.stage == .local } && staged.cards.contains { $0.stage == .prod })
        #expect(staged.userFlow == first)
    }
}
