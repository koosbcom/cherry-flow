import Foundation
import Testing
@testable import CherryCore

// CF-591: the visual plan end to end, from the planner's reply to the deliverable it creates: the user flow survives the
// trip, the plan list starts folded, and the delivery shows a timeline and scenario cards, old saves included. Invented data.

private let settings = ProjectSettings(stages: [.local, .prod], prodName: "production")

private let flowJSON = """
{"nodes":[
 {"id":"n1","kind":"start","label":"Opens the shop","detail":"The visitor lands on the plans page from the home page link."},
 {"id":"n2","kind":"task","label":"Picks a plan and goes on to the payment page","detail":"Chooses the basic or the full plan, compares the prices side by side and presses Continue to reach the payment page."},
 {"id":"n3","kind":"gateway","label":"Card accepted?","detail":"The bank answers within a few seconds whether the card is accepted."},
 {"id":"n4","kind":"end","label":"Plan active","detail":"The receipt shows the plan name and the plan starts at once."},
 {"id":"n5","kind":"end","label":"Tries another card","detail":"An error names the problem and the payment form stays filled in."}],
 "edges":[{"from":"n1","to":"n2"},{"from":"n2","to":"n3"},{"from":"n3","to":"n4","label":"yes"},{"from":"n3","to":"n5","label":"no"}]}
"""

private let scenarios = [
    AcceptanceScenario(id: "S1", text: "S1: I open the shop, pick the full plan, pay with a card the bank accepts and see the receipt with the plan name"),
    AcceptanceScenario(id: "S2", text: "S2: I pay with a card the bank refuses and see an error that names the problem, with the form still filled in"),
]

private func planReply(flow: String?) -> String {
    let extra = flow.map { #","userFlow":\#($0)"# } ?? ""
    let card = #"{"ref":"D1","title":"[Exemplo] Plans page","repo":"acme/shop","desc":"Topic: Plans","scenarios":["S1","S2"],"size":"small"}"#
    return "Here is the plan.\n\(replyStart)\n" + #"{"kind":"plan","cards":[\#(card)],"checkChanges":[]\#(extra)}"# + "\n\(replyEnd)\n"
}

private func parsedPlan(flow: String?) throws -> FeaturePlan {
    guard case let .success(.plan(plan)) = parseFeatureReply(planReply(flow: flow), expecting: FeatureReplyKind.plan) else {
        throw ReplyProblem("not a plan")
    }
    return plan
}

/// A locked draft with local on, dev turned off and prod on.
private func lockedDraft() -> FeatureDraft {
    var d = FeatureDraft(id: "f", project: "Exemplo", description: "Plans", at: noon)
    var choices = defaultStageChoices(settings)
    choices[1] = StageChoice(kind: .dev, on: false, reason: "no dev server here")
    d.deliverable = DeliverableDraft(feature: "Loja", name: "Planos", promise: "Visitors pick a plan and pay", scenarios: scenarios,
                                     steps: "Open the shop", stages: choices)
    d.lock(now: noon)
    return d
}

/// The deliverable the draft creates once its stage cards exist, saved and read back.
private func created(flow: String?) throws -> Deliverable {
    var draft = lockedDraft()
    #expect(draft.apply(.plan(try parsedPlan(flow: flow)), revision: draft.revision, now: ago(5)))
    let made = draft.createdDeliverable(rollout: nil, stageCards: [.local: "CF-914", .prod: "CF-916"], settings: settings, at: noon)
    return try JSONDecoder().decode(Deliverable.self, from: try JSONEncoder().encode(made))
}

/// S1 works, S2 doesn't, on the local stage's first round.
private let run = TestRun(stage: .local, checks: [
    ScenarioCheck(scenario: "S1", result: .works),
    ScenarioCheck(scenario: "S2", result: .doesntWork, saw: "No error, the page went blank"),
])

private func cards(_ d: Deliverable) -> [ScenarioCard] {
    scenarioCards(plan: testPlan(d, note: nil, settings: settings), run: run)
}

@Suite struct VisualPlanEndToEndTests {
    @Test("S1 the planner's user flow reaches the created deliverable") func s1FlowReachesDeliverable() throws {
        let sent = try parsedPlan(flow: flowJSON).userFlow
        let flow = try #require(sent)
        #expect(flow.nodes.map(\.id) == ["n1", "n2", "n3", "n4", "n5"])
        #expect(flow.validate().isEmpty)

        let d = try created(flow: flowJSON)
        #expect(d.userFlow == flow)
        #expect(d.scenarios.map(\.id) == ["S1", "S2"])

        // An invalid flow (an arrow to a node that doesn't exist) drops the diagram, never the plan.
        let broken = flowJSON.replacingOccurrences(of: #""to":"n5""#, with: #""to":"n9""#)
        let plan = try parsedPlan(flow: broken)
        #expect(plan.userFlow == nil)
        #expect(plan.cards.map(\.ref) == ["D1"])
        #expect(try created(flow: broken).userFlow == nil)
    }

    @Test("S2 the plan list starts folded and opens when a card is focused") func s2PlanListOpensOnFocus() {
        var list = PlanListState()
        list.show("f", focus: nil)
        #expect(!list.expanded("f"))
        #expect(!planListExpanded(was: false, editing: nil, creating: false))
        list.update("f", editing: "D1", creating: false)
        #expect(list.expanded("f"))
        #expect(planListExpanded(was: false, editing: "D1", creating: false))
        // Closing the editor keeps it open.
        list.update("f", editing: nil, creating: false)
        #expect(list.expanded("f"))
    }

    @Test("S3 local on, dev skipped, prod on gives a local then prod timeline and cards with the run's states") func s3TimelineAndCards() throws {
        let d = try created(flow: flowJSON)
        #expect(d.stages.map(\.kind) == [.local, .dev, .prod])
        let steps = stageTimeline(d, settings: settings)
        #expect(steps.map(\.kind) == [.local, .prod])

        let faces = cards(d)
        #expect(faces.map(\.id) == ["S1", "S2"])
        #expect(faces.map(\.result) == [.works, .doesntWork])
    }

    @Test("S4 every short text keeps to its limit and every full text keeps the original whole") func s4ShortAndFull() throws {
        var d = try created(flow: flowJSON)
        d.stages[0].decided = .rejected
        d.stages[0].reason = "The plan page is blank after paying with a card the bank refuses, and the error never shows"
        d.stages[0].at = noon
        d.stages[2].environment = "a very long production environment name"
        d.stages[2].defaultEnvironment = false
        let flow = try #require(d.userFlow)

        let nodes = diagramNodes(flow)
        #expect(nodes.count == flow.nodes.count)
        for (node, original) in zip(nodes, flow.nodes) {
            #expect(node.shown.count <= userFlowLabelMax, "\(node.shown)")
            #expect(node.accessibilityHint.contains(original.detail), "\(node.id)")
            let tile = tileText(label: node.accessibilityLabel, full: node.accessibilityHint, max: userFlowLabelMax)
            #expect(tile.shown.count <= userFlowLabelMax)
            #expect(tile.full.contains(original.detail))
        }
        #expect(nodes.contains { $0.shown.hasSuffix("…") }, "the long task label is cut")

        let steps = stageTimeline(d, settings: settings)
        #expect(steps.count == 2)
        for step in steps { #expect(step.short.count <= timelineLabelMax, "\(step.short)") }
        #expect(steps[0].full.contains(d.stages[0].reason ?? "-"))
        #expect(steps[1].full.contains("a very long production environment name"))

        for (card, original) in zip(cards(d), scenarios) {
            #expect(card.short.count <= scenarioCardLabelMax, "\(card.short)")
            #expect(card.full.contains(original.text))
        }
    }

    @Test("S5 a deliverable saved before userFlow loads without it and still shows a timeline and cards") func s5OldDeliverable() throws {
        let json = """
        {"id":"d-old","project":"Exemplo","feature":"Loja","name":"Planos","promise":"He picks a plan","steps":"Open the shop",
         "link":"","suggested":[],"cards":{},"finishTried":false,"announced":false,
         "scenarios":[{"id":"S1","text":"I pick a plan and see it active"},{"id":"S2","text":"A refused card shows an error"}],
         "stages":[{"kind":"local","round":1,"card":"CF-914","pins":[]},
                   {"kind":"dev","environment":"dev","round":1,"decided":"skipped","reason":"no dev server","pins":[]},
                   {"kind":"prod","environment":"production","round":1,"card":"CF-916","pins":[]}]}
        """
        let d = try JSONDecoder().decode(Deliverable.self, from: Data(json.utf8))
        #expect(d.userFlow == nil)
        #expect(stageTimeline(d, settings: settings).map(\.kind) == [.local, .prod])
        let faces = cards(d)
        #expect(faces.map(\.id) == ["S1", "S2"])
        #expect(faces.map(\.result) == [.works, .doesntWork])
    }
}
