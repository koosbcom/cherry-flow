import CherryCore
import Testing

// CF-588: the waves and cards of a proposed plan fold into one row; it opens when a card is edited or Create runs.

@Suite struct PlanListDisclosureTests {
    @Test("CF-588 plan list disclosure") func disclosure() {
        // Collapsed by default.
        #expect(planListExpanded(was: false, editing: nil, creating: false) == false)
        // A card in the side panel opens it.
        #expect(planListExpanded(was: false, editing: "D2", creating: false) == true)
        // Create opens it, so the cards have frames to fly from.
        #expect(planListExpanded(was: false, editing: nil, creating: true) == true)
        // Once open it stays open when the editor closes.
        #expect(planListExpanded(was: true, editing: nil, creating: false) == true)
        // Collapsed by the person with nothing active stays collapsed.
        let afterTap = false
        #expect(planListExpanded(was: afterTap, editing: nil, creating: false) == false)
    }

    @Test("CF-588 plan list summary") func summary() {
        func card(_ ref: String, _ deps: [String] = []) -> CardDraft {
            CardDraft(ref: ref, title: "Invented \(ref)", repo: "acme/widgets", desc: "", dependsOn: deps)
        }
        let plan = FeaturePlan(cards: [
            card("D1"), card("D2"), card("D3"),
            card("D4", ["D1"]), card("D5", ["D2"]), card("D6", ["D3"]),
            card("D7", ["D4", "D5"]),
        ])
        let s = planListSummary(plan, problems: 2)
        #expect(s.waves == 3)
        #expect(s.cards == 7)
        #expect(s.problems == 2)
    }
}
