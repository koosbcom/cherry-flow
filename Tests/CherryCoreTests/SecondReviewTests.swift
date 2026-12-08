import Foundation
import Testing
@testable import CherryCore

/// Found by the second round of the independent review.
@Suite struct SecondReviewTests {
    func offer(_ text: String) -> DecisionOption? { classify(ask: "Builder asks: which?\nDecider escalated: \(text)", pr: nil).recommended }

    @Test("the copied reply is the agent's exact text", arguments: ["exclude `src/**/*.gen.ts`", "use 2**10 rows", "merge [the fix](https://example.com/pull/9) first", "**/*.gen.ts stays out", "keep it (for now)"])
    func exact(_ reply: String) { #expect(offer("both work. Recommendation: \(reply)")?.action == .copyAndOpen(reply)) }

    @Test("the label is still easy to read") func label() {
        #expect(offer("Recommendation: merge [the fix](https://example.com/pull/9) **first**")?.label == "merge the fix first")
    }

    @Test("recommendations are found however they are marked", arguments: ["* Recommendation: use A", "## Recommendation: use A", "(Recommendation: use A)", "_Recommendation:_ use A", "**Recommendation**: use A", "**Recommendation: use A**", "both work — recommendation: use A", "- **My recommendation:** use A", "> Recommended: use A"])
    func marks(_ text: String) {
        for t in [text, "both work.\n" + text] { #expect(offer(t)?.action == .copyAndOpen("use A"), "\(t)") }
    }

    @Test("advice against something is never a recommendation", arguments: ["Not recommended: drop it", "this is not\nrecommended: drop it", "**Not recommended:** drop it", "I would never\nrecommend: drop it", "I don't recommend: drop it"])
    func against(_ text: String) { #expect(offer(text) == nil) }

    @Test("the schedule knows when it is backing off") func backingOff() {
        var s = PollSchedule()
        var seen: [Bool] = []
        for status in [200, 429, 503, 0, 200] { _ = s.next(visible: true, lastStatus: status); seen.append(s.backingOff) }
        #expect(seen == [false, true, true, true, false])
    }

    @Test("several new topics at once get their own colors") func colors() {
        var c = TopicColors()
        for t in ["A", "B", "C", "D", "E", "F"] { _ = c.color(project: "P", topic: t) }
        let live: Set<String> = ["A", "B", "C", "W", "X", "Y", "Z"]
        c.release(project: "P", live: live)
        #expect(Set(live.sorted().map { c.color(project: "P", topic: $0) }).count == 7)
        #expect(["A", "B", "C"].map { c.color(project: "P", topic: $0) } == [0, 1, 2])
    }
}
