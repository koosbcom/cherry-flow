import Foundation
import Testing
@testable import CherryCore

// CF-589: the stages of a deliverable as a short left-to-right timeline. Each step has a short label (name and state) and the
// full text (environment, state, card, decision date and reason) its tile opens.

private let settings = ProjectSettings(stages: [.local, .prod], prodName: "production")
private let scenarios = [AcceptanceScenario(id: "S1", text: "Plans: he picks one and pays")]

/// Local CF-914 and prod CF-916, dev turned off with a reason.
private func book() -> DeliverableBook {
    var choices = defaultStageChoices(settings)
    choices[1] = StageChoice(kind: .dev, on: false, reason: "no dev server here")
    let draft = DeliverableDraft(feature: "Loja", name: "Planos", promise: "He picks a plan", scenarios: scenarios, steps: "Open the shop", stages: choices)
    let d = Deliverable(draft: draft, project: "Exemplo", rollout: nil, estimate: nil, at: noon, stageCards: [.local: "CF-914", .prod: "CF-916"], settings: settings)
    var b = DeliverableBook(); _ = b.save(d, board: [], dispatcher: DispatcherData()); return b
}
private func board(_ stages: [String: (CardStage, Bool)]) -> [FeatureCard] {
    stages.sorted { $0.key < $1.key }.map { id, s in
        FeatureCard(id: id, project: "Exemplo", feature: "Loja", seen: SeenCard(title: id, shortLink: id, stage: s.0, started: s.1))
    }
}
private func dispatcher(_ cards: [String: (Phase, String?)]) -> DispatcherData {
    DispatcherData(cards: Dictionary(uniqueKeysWithValues: cards.map { id, s in (id, CardState(shortLink: id, phase: s.0, resumeTo: s.1)) }))
}

@Suite struct StageTimelineTests {
    @Test("local on, dev skipped and prod on give two steps, local then prod") func skippedLeftOut() {
        let d = book().deliverables[0]
        #expect(d.stages.map(\.kind) == [.local, .dev, .prod])
        #expect(d.stages[1].decided == .skipped)
        let steps = stageTimeline(d, settings: settings)
        #expect(steps.map(\.kind) == [.local, .prod])
        // A skipped stage's reason shows nowhere.
        #expect(!steps.contains { $0.full.contains("no dev server here") || $0.short.contains("no dev server here") })
    }

    @Test("no stages, or every stage skipped, give no steps") func empty() {
        var d = book().deliverables[0]
        for i in d.stages.indices { d.stages[i].decided = .skipped }
        #expect(stageTimeline(d, settings: settings).isEmpty)
        d.stages = []
        #expect(stageTimeline(d, settings: settings).isEmpty)
    }

    @Test("every short label has at most 24 characters, and the full text has the card and the reason") func shortAndFull() {
        var b = book()
        _ = b.look(board(["CF-914": (.done, true), "CF-916": (.needsYou, true)]), dispatcher: dispatcher(["CF-916": (.asking, "stage")]))
        var d = b.deliverables[0]
        d.stages[2].environment = "a very long production environment name"
        d.stages[2].defaultEnvironment = false
        d.stages[0].decided = .rejected
        d.stages[0].reason = "The plan page is blank"
        d.stages[0].at = noon
        let steps = stageTimeline(d, settings: settings)
        #expect(steps.count == 2)
        for step in steps { #expect(step.short.count <= 24, "\(step.short)") }
        #expect(steps[0].full.contains("CF-914"))
        #expect(steps[0].full.contains("The plan page is blank"))
        #expect(steps[1].full.contains("CF-916"))
        #expect(steps[1].full.contains("a very long production environment name"))
        // The full text says more than the label, so the tile opens.
        #expect(steps.allSatisfy { $0.full.count > $0.short.count })
    }

    @Test("a long one-word environment keeps the start of its name beside the state", arguments: ["PreproductionWest", "ProductionEastBlue"])
    func longOneWordName(_ env: String) {
        var d = book().deliverables[0]
        d.stages[2].environment = env
        d.stages[2].defaultEnvironment = false
        let prod = stageTimeline(d, settings: settings)[1]
        #expect(prod.short.count <= 24, "\(prod.short)")
        #expect(prod.short.hasPrefix(String(env.prefix(8))), "\(prod.short)")
        #expect(prod.short.hasSuffix(" · Waiting"), "\(prod.short)")
    }

    @Test("approved gives passed, waiting for his approval gives needsYou") func approvedAndWaiting() {
        var b = book()
        _ = b.look(board(["CF-914": (.done, true), "CF-916": (.needsYou, true)]), dispatcher: dispatcher(["CF-916": (.asking, "stage")]))
        var d = b.deliverables[0]
        d.stages[0].decided = .approved
        d.stages[0].at = noon
        let steps = stageTimeline(d, settings: settings)
        #expect(steps.map(\.tone) == [.passed, .needsYou])
    }

    @Test("approved on its card gives passed too") func approvedOnCard() {
        var b = book()
        _ = b.look(board(["CF-914": (.done, true), "CF-916": (.resting, false)]), dispatcher: DispatcherData())
        let steps = stageTimeline(b.deliverables[0], settings: settings)
        #expect(steps.map(\.tone) == [.passed, .waiting])
    }

    @Test("a stage card at work gives running") func running() {
        var b = book()
        _ = b.look(board(["CF-914": (.moving, true), "CF-916": (.resting, false)]), dispatcher: DispatcherData())
        let steps = stageTimeline(b.deliverables[0], settings: settings)
        #expect(steps.map(\.tone) == [.running, .waiting])
    }

    @Test("a stopped stage gives failed, and so does a rejected one") func stoppedAndRejected() {
        var b = book()
        _ = b.look(board(["CF-914": (.done, true), "CF-916": (.resting, true)]), dispatcher: dispatcher(["CF-916": (.stopped, nil)]))
        var d = b.deliverables[0]
        #expect(d.stuck?.trouble == .stopped)
        #expect(stageTimeline(d, settings: settings).map(\.tone) == [.passed, .failed])
        d.stages[0].decided = .rejected
        #expect(stageTimeline(d, settings: settings).first?.tone == .failed)
    }

    @Test("the full text is built with coreText from the Deliverables table") func translated() {
        var b = book()
        _ = b.look(board(["CF-914": (.done, true), "CF-916": (.needsYou, true)]), dispatcher: dispatcher(["CF-916": (.asking, "stage")]))
        let steps = withCoreText({ key, table in "«\(table)»\(key)" }) { stageTimeline(b.deliverables[0], settings: settings) }
        #expect(steps[1].full.contains("«Deliverables»Environment: "))
        #expect(steps[1].full.contains("«Deliverables»Card: "))
        #expect(!steps[1].full.replacingOccurrences(of: "«Deliverables»", with: "").contains("«"))
    }

    @Test("S5 old deliverable timeline") func oldDeliverable() throws {
        let json = """
        {"id":"d-1","project":"Exemplo","feature":"Loja","name":"Planos","promise":"He picks a plan","steps":"Open the shop",
         "link":"https://example.com","suggested":["steps"],"cards":{},"finishTried":false,"announced":false,"outOfScope":[],
         "stages":[{"kind":"local","card":"CF-914","round":1,"pins":[],"decided":"approved"},
                   {"kind":"dev","round":1,"pins":[],"decided":"skipped","reason":"no dev server here"},
                   {"kind":"prod","environment":"production","card":"CF-916","round":1,"pins":[]}]}
        """
        let d = try JSONDecoder().decode(Deliverable.self, from: Data(json.utf8))
        #expect(d.userFlow == nil)
        let steps = stageTimeline(d, settings: nil)
        #expect(steps.map(\.kind) == [.local, .prod])
        #expect(steps.map(\.tone) == [.passed, .waiting])
        #expect(steps.allSatisfy { !$0.short.isEmpty && $0.short.count <= 24 })
    }
}
