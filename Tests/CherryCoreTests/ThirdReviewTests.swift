import Foundation
import Testing
@testable import CherryCore

/// Found by the third round of the independent review.
@Suite struct ThirdReviewTests {
    func copied(_ ask: String) -> String? {
        guard case .copyAndOpen(let t)? = classify(ask: ask, pr: nil).recommended?.action else { return nil }
        return t
    }
    func decider(_ text: String) -> String? { copied("Builder asks: which?\nDecider escalated: \(text)") }

    @Test("the decider's recommendation counts, not the builder's") func whose() {
        #expect(copied("Builder asks: A or B? Recommendation: use A\nDecider escalated: A loses data. Recommendation: use B") == "use B")
        #expect(copied("Builder asks: A or B? Recommendation: use A\nDecider escalated: both are risky, your call.") == nil)
        #expect(copied("Builder asks: A or B? Recommendation: use A") == "use A")
    }

    @Test("two different recommendations are no recommendation") func several() {
        #expect(decider("Recommendation: use A\nOn reflection.\nRecommendation: use B") == nil)
        #expect(decider("Recommendation: use A. Recommendation: use B") == nil)
        #expect(decider("Recommendation: use A\n**Recommendation:** use A") == "use A")
    }

    @Test("it may stand on the next line") func nextLine() {
        #expect(decider("both work.\n**Recommendation:**\n\nuse A") == "use A")
        #expect(decider("## Recommendation:\n- use A") == "use A")
        #expect(decider("both work.\nRecommendation:") == nil)
    }

    @Test("saying there is none is not a recommendation", arguments: ["Recommendation: N/A", "Recommendation: none, this is your call", "Recommendation: No recommendation.", "Recommendation: TBD", "it is no longer\nrecommended: drop it", "Recommendation: -"])
    func none(_ text: String) { #expect(decider(text) == nil) }

    @Test("but real replies that begin alike are") func alike() {
        #expect(decider("Recommendation: nonetheless use A") == "nonetheless use A")
        #expect(decider("Recommendation: no, keep the old one") == "no, keep the old one")
    }

    @Test("bold that ends inside the reply leaves no marks") func bold() {
        #expect(decider("**Recommendation: use A** because B is slow") == "use A because B is slow")
    }

    @Test("long runs of blank lines are fast") func blankLines() {
        let ask = "Builder asks: which?\nDecider escalated: x" + String(repeating: "\n", count: 16_000) + "Recommendation: use A"
        let took = ContinuousClock().measure { #expect(copied(ask) == "use A") }
        #expect(took < .seconds(1))
    }
}
