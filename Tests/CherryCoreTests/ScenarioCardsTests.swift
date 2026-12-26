import Foundation
import Testing
@testable import CherryCore

// CF-590: each scenario of a deliverable as a card with its id, a short label, its test state and the full text.

@Suite struct ScenarioCardsTests {
    private typealias Item = TestPlan.Item

    private func plan(_ items: [Item]) -> TestPlan {
        TestPlan(phase: .testing, stage: .local, stageName: "local", defaultStageName: true, round: 1,
                 link: nil, needs: [], steps: [], items: items, pins: [], worded: false)
    }

    private let three = [
        Item(id: "S1", text: "Opens the shop and sees the plans"),
        Item(id: "S2", text: "Picks the full plan and pays with a card that the bank accepts at once", lookFor: "The receipt with the plan name"),
        Item(id: "S3", text: "Goes back from the payment", evidence: "Clicked Back, the plans page came back"),
    ]

    @Test("plan order, Not tested without a result") func planOrder() {
        let cards = scenarioCards(plan: plan(three), run: nil)
        #expect(cards.map(\.id) == ["S1", "S2", "S3"])
        #expect(cards.allSatisfy { $0.result == .notTested })
    }

    @Test("works, doesn't work and couldn't try come from the run's checks") func results() {
        let run = TestRun(stage: .local, checks: [
            ScenarioCheck(scenario: "S3", result: .couldntTry),
            ScenarioCheck(scenario: "S1", result: .works),
            ScenarioCheck(scenario: "S2", result: .doesntWork, saw: "No receipt"),
            ScenarioCheck(scenario: "S9", result: .works),
        ])
        let cards = scenarioCards(plan: plan(three), run: run)
        #expect(cards.map(\.id) == ["S1", "S2", "S3"])
        #expect(cards.map(\.result) == [.works, .doesntWork, .couldntTry])
    }

    @Test("a run that skips a scenario leaves it Not tested") func partialRun() {
        let run = TestRun(stage: .local, checks: [ScenarioCheck(scenario: "S2", result: .works)])
        #expect(scenarioCards(plan: plan(three), run: run).map(\.result) == [.notTested, .works, .notTested])
    }

    @Test("short is at most 40 characters and has no id") func short() {
        let cards = scenarioCards(plan: plan(three), run: nil)
        for card in cards {
            #expect(card.short.count <= 40)
            #expect(!card.short.contains(card.id))
            #expect(!card.short.isEmpty)
        }
        #expect(cards[0].short == "Opens the shop and sees the plans")
        #expect(cards[1].short.hasSuffix("…"))
    }

    @Test("a scenario that starts with its own id shows it once") func leadingID() {
        let items = [Item(id: "S1", text: "S1: Opens the shop"), Item(id: "S2", text: "S2 - Picks a plan"), Item(id: "S3", text: "S3. Pays"),
                     Item(id: "S4", text: "S4 Goes back"), Item(id: "S5", text: "S10 is another scenario"), Item(id: "S6", text: "S6")]
        let cards = scenarioCards(plan: plan(items), run: nil)
        #expect(cards.map(\.short) == ["Opens the shop", "Picks a plan", "Pays", "Goes back", "S10 is another scenario", ""])
        #expect(cards[0].full == "S1: Opens the shop")
        #expect(cards[5].full == "S6")
    }

    @Test("full has the whole text, what to look for and what the agent saw") func full() {
        let cards = scenarioCards(plan: plan(three), run: nil)
        #expect(cards[0].full == "Opens the shop and sees the plans")
        #expect(cards[1].full.contains(three[1].text))
        #expect(cards[1].full.contains("Look for: The receipt with the plan name"))
        #expect(!cards[1].full.contains("The agent saw"))
        #expect(cards[2].full.contains(three[2].text))
        #expect(cards[2].full.contains("The agent saw: Clicked Back, the plans page came back"))
        #expect(!cards[2].full.contains("Look for"))
    }

    @Test("full is translated through coreText with the ScenarioCards table") func fullTranslated() {
        let full = withCoreText({ key, table in
            guard table == "ScenarioCards" else { return key }
            return ["Look for: %@": "O que olhar: %@", "The agent saw: %@": "O que o agente viu: %@"][key] ?? key
        }) {
            scenarioCards(plan: plan([Item(id: "S1", text: "Abre a loja", lookFor: "Os planos", evidence: "Abri")]), run: nil)[0].full
        }
        #expect(full == "Abre a loja\n\nO que olhar: Os planos\n\nO que o agente viu: Abri")
    }

    @Test("an accepted deliverable shows its saved results, a waiting stage only its own") func acceptedRun() throws {
        var d = try JSONDecoder().decode(Deliverable.self, from: Data(Self.oldJSON.utf8))
        d.testRun = TestRun(stage: .prod, round: 1, checks: [ScenarioCheck(scenario: "S1", result: .works)])
        let other = plan([Item(id: "S1", text: "Opens the shop")])
        #expect(scenarioCardsRun(d, plan: other) == nil)
        d.acceptedAt = Date(timeIntervalSince1970: 0)
        var accepted = other
        accepted.phase = .preview(place: "")
        accepted.stage = nil
        #expect(scenarioCards(plan: accepted, run: scenarioCardsRun(d, plan: accepted)).map(\.result) == [.works])
        #expect(scenarioCardsRun(d, plan: other) == nil)
    }

    private static let oldJSON = """
        {"id":"d-1","project":"Exemplo","feature":"Loja","name":"Planos","promise":"He picks a plan","steps":"Open the shop",
         "link":"https://example.com","suggested":[],"cards":{},"finishTried":false,"announced":false,
         "scenarios":[{"id":"S1","text":"Opens the shop"},{"id":"S2","text":"Picks a plan"}]}
        """

    @Test("S5 old deliverable cards") func oldDeliverable() throws {
        let json = """
        {"id":"d-1","project":"Exemplo","feature":"Loja","name":"Planos","promise":"He picks a plan","steps":"Open the shop",
         "link":"https://example.com","suggested":[],"cards":{},"finishTried":false,"announced":false,
         "scenarios":[{"id":"S1","text":"Opens the shop"},{"id":"S2","text":"Picks a plan"}]}
        """
        let d = try JSONDecoder().decode(Deliverable.self, from: Data(json.utf8))
        #expect(d.userFlow == nil)
        #expect(d.testRun == nil)
        let cards = scenarioCards(plan: testPlan(d, note: nil), run: d.testRun)
        #expect(cards.map(\.id) == ["S1", "S2"])
        #expect(cards.allSatisfy { $0.result == .notTested })
        #expect(cards.map(\.full) == ["Opens the shop", "Picks a plan"])
    }
}
