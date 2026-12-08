import Foundation
import Testing
@testable import CherryCore

/// A recommendation is offered whole or not at all.
@Suite struct WholeRecommendationTests {
    func copied(_ ask: String) -> String? {
        guard case .copyAndOpen(let t)? = classify(ask: ask, pr: nil).recommended?.action else { return nil }
        return t
    }
    func decider(_ text: String) -> String? { copied("Builder asks: which?\nDecider escalated: \(text)") }

    @Test("it keeps the lines that follow") func following() {
        #expect(decider("Recommendation: drop the old table\nOnly after the backup is verified.") == "drop the old table\nOnly after the backup is verified.")
        #expect(decider("Recommendation:\n- Back up the table\n- Drop the old one\n\nOther notes.") == "- Back up the table\n- Drop the old one")
        #expect(decider("Recommendation: use A\n\nOther notes.") == "use A")
    }

    @Test("text the dispatcher may have cut gives none") func cut() {
        let start = "Recommendation: drop it ", short = start + String(repeating: "x", count: 750 - start.count), full = short + String(repeating: "x", count: 50)
        #expect(decider(short) == String(short.dropFirst("Recommendation: ".count)))
        #expect(decider(full) == nil)
        // The dispatcher counts like JavaScript, where an emoji is two.
        #expect(decider(start + String(repeating: "🍒", count: 388)) == nil)
        #expect(copied("the decider escalated 1 readiness question(s):\n- Which region? (why: spend. Recommendation: use the nearest)") == nil)
    }

    @Test("a cut that falls on blanks is noticed, as it arrives from Trello", arguments: [" ", "\n", "  \n  "])
    func cutOnBlank(_ gap: String) {
        let body = "Recommendation: drop it " + String(repeating: "x", count: 800 - 24 - gap.count) + gap // what the dispatcher keeps
        let comment = "Dispatcher | Sergio ask: Builder asks: which?\nDecider escalated: \(body)"
        for text in [comment, comment + "\nReply with a comment on this card; I pass it on and resume."] {
            let ask = latestAsk([TrelloComment(at: noon, text: text)])?.text ?? ""
            #expect(ask.contains("drop it") && copied(ask) == nil)
        }
    }

    @Test("small traps") func traps() {
        #expect(decider("Recommendation: use A\r\nonly after B") == "use A\nonly after B")
        #expect(decider("(Recommendation: use A) since f(x) is slow") == "use A since f(x) is slow")
        #expect(decider("Recommendation:\nNot recommended: drop it") == nil)
    }

    @Test("marks do not hide a none or a not", arguments: ["Recommendation: **none**", "Recommendation: _None_, your call", "B is **not**\nrecommended: drop it"])
    func marks(_ text: String) { #expect(decider(text) == nil) }

    @Test("a bracket that closes early leaves no mark") func bracket() { #expect(decider("(Recommendation: use A) since B is slow") == "use A since B is slow") }

    @Test("plain words work too") func recommend() { #expect(decider("I recommend: use A") == "use A" && decider("We do not recommend: use A") == nil) }
}
