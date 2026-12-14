import Foundation
import Testing
@testable import CherryCore

// Step 12, part A: the plan the test panel shows, built by code from the deliverable, the stage note and the wording.

private let planSettings = ProjectSettings(stages: [.local, .dev, .prod], devName: "staging", devURL: "https://staging.example.com", prodName: "production", prodURL: "https://example.com")
private let cartScenarios = [AcceptanceScenario(id: "S1", text: "I add a lamp, reload, and the lamp is still in the cart."),
                             AcceptanceScenario(id: "S2", text: "I open the shop on the iPad and see the same cart.")]

/// A staged deliverable (local CF-10, dev CF-12, prod CF-13), saved in a book.
private func stagedBook(skipDev: Bool = false, steps: String = "1. Open the shop\n2. Add a lamp") -> DeliverableBook {
    var choices = defaultStageChoices(planSettings)
    if skipDev { choices[1] = StageChoice(kind: .dev, on: false, reason: "Nothing on staging uses it") }
    let draft = DeliverableDraft(feature: "Saved cart", name: "Saved cart", promise: "People find their cart again.", scenarios: cartScenarios,
                                 steps: steps, link: "https://example.com/cart", stages: choices)
    let d = Deliverable(draft: draft, project: "Storefront", rollout: nil, estimate: nil, at: noon,
                        stageCards: [.local: "CF-10", .dev: "CF-12", .prod: "CF-13"], settings: planSettings)
    var b = DeliverableBook(); _ = b.save(d, board: [], dispatcher: DispatcherData()); return b
}
private func cards(_ stages: [String: CardStage], feature: String = "Saved cart") -> [FeatureCard] {
    stages.sorted { $0.key < $1.key }.map { id, stage in
        FeatureCard(id: id, project: "Storefront", feature: feature, seen: SeenCard(title: id, shortLink: id, stage: stage, started: stage != .resting))
    }
}
/// A deliverable with one rollout card (CF-3), no stages.
private func rolloutBook(rollout: CardStage, runsIn: RunsIn? = nil) -> DeliverableBook {
    var d = Deliverable(project: "Storefront", feature: "Saved cart", name: "Saved cart", steps: "Open the shop and add a lamp", link: "https://example.com", rollout: "CF-3")
    d.scenarios = cartScenarios; d.runsIn = runsIn
    let board = cards(["CF-2": .done, "CF-3": rollout])
    var b = DeliverableBook(); _ = b.save(d, board: board, dispatcher: DispatcherData()); _ = b.look(board, dispatcher: DispatcherData()); return b
}

@Suite struct TestPlanTests {
    @Test("staged, local waiting: testing local, round 1, with the note's link, needs, steps, scenarios and sorted pins") func localWaiting() {
        var book = stagedBook()
        _ = book.look(cards(["CF-9": .done, "CF-10": .needsYou, "CF-12": .resting, "CF-13": .resting]), dispatcher: DispatcherData())
        let d = book.deliverables[0]
        let note = parseStageNote("""
        Link: http://localhost:3000
        Needs: Tailscale on
        Steps: 1. Run the shop locally 2. Open the cart
        Pinned: acme/storefront@def5678
        Pinned: acme/api@abc1234
        Try: S1: add a lamp, then reload
        Expect: S1: the lamp stays
        Proof: S1: screenshot /tmp/proof/s1.png
        Evidence: S2: same cart on the iPad
        Evidence: S9: not a scenario of this deliverable
        """)
        let p = testPlan(d, note: note)
        #expect(p.phase == .testing)
        #expect(p.stage == .local && p.stageName == "local" && p.round == 1)
        #expect(p.link == "http://localhost:3000")
        #expect(p.needs == ["Tailscale on"])
        #expect(p.steps == ["Run the shop locally", "Open the cart"])
        #expect(p.pins == ["acme/api@abc1234", "acme/storefront@def5678"])
        #expect(p.items.map(\.id) == ["S1", "S2"])
        #expect(p.items[0].text == cartScenarios[0].text)
        #expect(p.items[0].tryText == "add a lamp, then reload" && p.items[0].expect == "the lamp stays")
        #expect(p.items[0].proof == [.screenshot(path: "/tmp/proof/s1.png")])
        #expect(p.items[1].evidence == "same cart on the iPad" && p.items[1].tryText == nil)
        #expect(!p.worded && p.items.allSatisfy { !$0.suggested && $0.lookFor == nil })
    }

    @Test("an old note without steps or link: the deliverable's steps, numbers stripped, and its link") func fallbacks() {
        var book = stagedBook()
        _ = book.look(cards(["CF-9": .done, "CF-10": .needsYou, "CF-12": .resting, "CF-13": .resting]), dispatcher: DispatcherData())
        let d = book.deliverables[0]
        let p = testPlan(d, note: parseStageNote("Pinned: acme/storefront@abc1234\nEvidence: S1: works"))
        #expect(p.steps == ["Open the shop", "Add a lamp"])
        #expect(p.link == "https://example.com/cart")
        #expect(testPlan(d, note: nil).steps == ["Open the shop", "Add a lamp"])
        #expect(testPlan(d, note: nil).pins.isEmpty)
    }

    @Test("staged, nothing waits: a preview of the next stage, local first, then dev on its environment") func previews() {
        var book = stagedBook()
        let id = book.deliverables[0].id
        _ = book.look(cards(["CF-9": .moving, "CF-10": .resting, "CF-12": .resting, "CF-13": .resting]), dispatcher: DispatcherData())
        var p = testPlan(book.deliverables[0], note: nil)
        #expect(p.phase == .preview(place: "locally") && p.stage == .local && p.stageName == "local")
        #expect(p.items.map(\.id) == ["S1", "S2"])
        _ = book.look(cards(["CF-9": .done, "CF-10": .needsYou, "CF-12": .resting, "CF-13": .resting]), dispatcher: DispatcherData())
        book.approveStage(id, pins: ["acme/storefront@abc1234"], link: nil, now: noon)
        _ = book.look(cards(["CF-9": .done, "CF-10": .done, "CF-12": .moving, "CF-13": .resting]), dispatcher: DispatcherData())
        p = testPlan(book.deliverables[0], note: nil)
        #expect(p.phase == .preview(place: "on staging") && p.stage == .dev && p.stageName == "staging")
        _ = book.look(cards(["CF-9": .done, "CF-10": .done, "CF-12": .needsYou, "CF-13": .resting]), dispatcher: DispatcherData())
        p = testPlan(book.deliverables[0], note: nil)
        #expect(p.phase == .testing && p.stage == .dev && p.stageName == "staging")
    }

    @Test("staged with dev skipped: after local, production is next, then it is tested there") func devSkipped() {
        var book = stagedBook(skipDev: true)
        let id = book.deliverables[0].id
        _ = book.look(cards(["CF-9": .done, "CF-10": .needsYou, "CF-13": .resting]), dispatcher: DispatcherData())
        book.approveStage(id, pins: ["acme/storefront@abc1234"], link: nil, now: noon)
        _ = book.look(cards(["CF-9": .done, "CF-10": .done, "CF-13": .moving]), dispatcher: DispatcherData())
        var p = testPlan(book.deliverables[0], note: nil)
        #expect(p.phase == .preview(place: "in production") && p.stage == .prod && p.stageName == "production")
        _ = book.look(cards(["CF-9": .done, "CF-10": .done, "CF-13": .needsYou]), dispatcher: DispatcherData())
        p = testPlan(book.deliverables[0], note: nil)
        #expect(p.phase == .testing && p.stage == .prod)
        book.approveStage(id, pins: ["acme/storefront@abc1234"], link: nil, now: noon)
        #expect(testPlan(book.deliverables[0], note: nil).phase == .preview(place: ""))
    }

    @Test("without stages: a preview in production or on the test environment, testing once ready, none once accepted") func noStages() {
        var p = testPlan(rolloutBook(rollout: .moving).deliverables[0], note: nil)
        #expect(p.phase == .preview(place: "in production") && p.stage == nil && p.stageName == "production" && p.round == 1)
        p = testPlan(rolloutBook(rollout: .moving, runsIn: .test("qa")).deliverables[0], note: nil)
        #expect(p.phase == .preview(place: "on qa") && p.stageName == "qa")
        var book = rolloutBook(rollout: .done)
        p = testPlan(book.deliverables[0], note: nil)
        #expect(book.deliverables[0].status == .ready && p.phase == .testing && p.stage == nil)
        #expect(p.steps == ["Open the shop and add a lamp"] && p.link == "https://example.com" && p.pins.isEmpty)
        book.accept(book.deliverables[0].id, now: noon)
        #expect(testPlan(book.deliverables[0], note: nil).phase == .preview(place: ""))
    }

    @Test("the wording is used only while its key matches; needs merge without repeats") func wording() {
        var book = stagedBook()
        _ = book.look(cards(["CF-9": .done, "CF-10": .needsYou, "CF-12": .resting, "CF-13": .resting]), dispatcher: DispatcherData())
        let id = book.deliverables[0].id
        let note = parseStageNote("Needs: Tailscale on\nPinned: acme/storefront@abc1234")
        let key = wordingKey(book.deliverables[0], note: note)
        book.setWording(id, TestWording(key: key, needs: ["tailscale ON", "The iPad"], lookFor: ["S1": "The lamp is in the cart after the reload.", "S7": "nothing"]))
        var p = testPlan(book.deliverables[0], note: note)
        #expect(p.worded)
        #expect(p.needs == ["Tailscale on", "The iPad"])
        #expect(p.items[0].lookFor == "The lamp is in the cart after the reload." && p.items[1].lookFor == nil)
        book.setWording(id, TestWording(key: key + "-old", needs: ["The iPad"], lookFor: ["S1": "x"]))
        p = testPlan(book.deliverables[0], note: note)
        #expect(!p.worded && p.needs == ["Tailscale on"] && p.items[0].lookFor == nil)
    }

    @Test("suggested scenarios are marked until he keeps them; a deliverable with scenarios gets no suggestion") func suggested() {
        var d = Deliverable(project: "Storefront", feature: "Old one", name: "Old one", rollout: "CF-3")
        var book = DeliverableBook(); _ = book.save(d, board: [], dispatcher: DispatcherData())
        let id = book.deliverables[0].id
        book.suggestScenarios(id, cartScenarios)
        d = book.deliverables[0]
        #expect(d.scenarios == cartScenarios && d.suggested.contains("scenarios"))
        #expect(testPlan(d, note: nil).items.allSatisfy { $0.suggested })
        book.suggestScenarios(id, [AcceptanceScenario(id: "S1", text: "Something else")])
        #expect(book.deliverables[0].scenarios == cartScenarios)
        let edited = [AcceptanceScenario(id: "S1", text: "I add a lamp and it stays.")]
        book.keepScenarios(id, edited)
        d = book.deliverables[0]
        #expect(d.scenarios == edited && !d.suggested.contains("scenarios"))
        #expect(testPlan(d, note: nil).items.allSatisfy { !$0.suggested })
        book.suggestScenarios(id, cartScenarios)
        #expect(book.deliverables[0].scenarios == edited && !book.deliverables[0].suggested.contains("scenarios"))
    }

    @Test("short pins: repo and 7 characters of the sha; anything else as it is") func short() {
        #expect(shortPins(["acme/cherry-flow@abc1234def5678", "acme/deals@9f8e7d6"]) == "cherry-flow@abc1234, deals@9f8e7d6")
        #expect(shortPins(["not a pin", "acme/x@zzz"]) == "not a pin, acme/x@zzz")
        #expect(shortPins([]) == "")
    }
}
