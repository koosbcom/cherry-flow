import Foundation
import Testing
@testable import CherryCore

/// Found by the independent review of step 1.
@Suite struct ReviewFindingsTests {
    @Test("an unread question never shows the old one") func unread() {
        let comments = ["id-AAAA1111": [CardComment(at: ago(90), text: "Dispatcher | Sergio ask: Verifier run failed: error.")]]
        let lists = [CardList(name: "Needs Sergio", cards: [card("AAAA1111")])]
        func first(_ unread: Set<String>) -> Decision? { buildSnapshot(boardLists: lists, dispatcher: DispatcherData(), t3: nil, comments: comments, unread: unread, now: noon).decisions().first }
        #expect(first([])?.kind == .retryAgent)
        #expect(first(["id-AAAA1111"])?.kind == .other && first(["id-AAAA1111"])?.recommended == nil && first(["id-AAAA1111"])?.lowRisk == false)
        #expect(first(["id-AAAA1111"])?.question == "The latest question could not be read. Open the card.")
    }

    @Test("back-off ends only with a success") func backOff() {
        var s = PollSchedule()
        #expect([429, 429, 503, 0, 429, 200, 503].map { s.next(visible: true, lastStatus: $0) } == [120, 240, 240, 240, 480, 60, 60])
    }

    @Test("silence counts from when the phase began") func resumed() {
        func reason(_ phaseAt: Date) -> String? {
            stuckReason(card("AAAA1111"), CardState(shortLink: "AAAA1111", phase: .building, phaseAt: phaseAt, builder: "b"), list: .building, t3: T3Activity([T3Thread(id: "b", updatedAt: ago(240), active: false)]), known: [], now: noon)
        }
        #expect(reason(ago(0.1)) == nil)
        #expect(reason(ago(45)) == "No activity for 45 min")
    }

    @Test("topics that left the board give their colors back") func colors() {
        var c = TopicColors()
        let old = (1...9).map { "T\($0)" }
        for t in old { _ = c.color(project: "Storefront", topic: t) }
        let live: Set<String> = ["T2", "T8", "T9", "New"]
        c.release(project: "Storefront", live: live)
        let kept = c.color(project: "Storefront", topic: "T2")
        #expect(kept == 1)
        #expect(Set(live.sorted().map { c.color(project: "Storefront", topic: $0) }).count == 4)
        var few = TopicColors()
        let a = few.color(project: "Billing", topic: "A"), b = few.color(project: "Billing", topic: "B")
        few.release(project: "Billing", live: ["B"]) // plenty of colors left, so A may come back to its own
        #expect(few.color(project: "Billing", topic: "A") == a && few.color(project: "Billing", topic: "B") == b)
    }

    @Test("only a real recommendation is offered, whole") func recommendation() {
        func offered(_ text: String) -> String? { classify(ask: "Builder asks: which?\nDecider escalated: \(text)", pr: nil).recommended?.label }
        #expect(offered("Not recommended: drop it now, data is lost.") == nil)
        #expect(offered("both work. **Recommendation:** round per line") == "round per line")
        let long = "use the new table " + String(repeating: "and keep the old one ", count: 25) + "but never in production"
        #expect(offered("it depends.\n- My recommendation: \(long)") == long)
    }

    @Test("finished cards that were archived still count for their project") func archived() {
        let d = DispatcherData(cards: ["gone": CardState(shortLink: "GONE0001", phase: .done, business: "storefront"), "odd": CardState(shortLink: "ODD00001", phase: .done, business: "elsewhere")])
        let s = buildSnapshot(boardLists: [CardList(name: "To Do", cards: [card("AAAA1111")])], dispatcher: d, t3: nil, now: noon)
        #expect(s.links(project: "Storefront") == ["AAAA1111", "GONE0001"] && s.projects == ["Storefront"])
    }

    @Test("cards that are done, dropped or parked are never stuck") func notStuck() {
        let state = CardState(shortLink: "AAAA1111", phase: .building, blocked: 3)
        for list in ["Done", "Discarded", "Backlog"] {
            #expect(buildSnapshot(boardLists: [CardList(name: list, cards: [card("AAAA1111")])], dispatcher: DispatcherData(cards: ["id-AAAA1111": state]), t3: nil, now: noon).stuck().isEmpty)
        }
    }
}
