import Foundation
import Testing
@testable import CherryCore

@Suite struct AnswerOffersTests {
    private let pr = URL(string: "https://github.com/acme/storefront/pull/7")!

    @Test("shows only replies somebody will read as meant") func offers() {
        var d = classify(ask: "Verifier run failed: error. Reply anything to re-run verification.", pr: pr)
        d.answer = .yes(AnswerWindow(askAt: noon, resumeTo: "ci"))
        #expect(d.recommended.map(d.offers) == true)
        d.answer = .yes(AnswerWindow(askAt: noon, resumeTo: "starting")) // only "retry" would work
        #expect(d.recommended.map(d.offers) == false)
        d.answer = .no("stopped")
        #expect(d.recommended.map(d.offers) == false)
        #expect(d.alternatives.count == 2 && d.alternatives.allSatisfy(d.offers)) // opening pages stays
        var table = classify(ask: "Builder asks: which?\nDecider escalated: both work. Recommendation: Option A | B", pr: nil)
        table.answer = .yes(AnswerWindow(askAt: noon, resumeTo: "building"))
        #expect(table.recommended != nil && table.recommended.map(table.offers) == false)
    }

    @Test("CF-643 every Operator option is offered while the builder waits") func operatorOptions() {
        let ask = """
        Operator escalated: Charge the new export by page or by file?
        Why it is yours: product
        Evidence:
        - Sources/Export/Exporter.swift:40 writes one file per order.
        Recommendation: Charge by file; pages vary too much between customers.
        Options:
        1. Charge by file
        2. Charge by page
        Split: Ship export without billing first, then a card for billing.
        """
        var d = classify(ask: ask, pr: pr, project: "Storefront")
        d.answer = .yes(AnswerWindow(askAt: noon, resumeTo: "building"))
        #expect(d.recommended.map(d.offers) == true)
        #expect(d.alternatives.count == 5)
        for o in d.alternatives { #expect(d.offers(o), "\(o.label)") }
    }

    @Test("says when no agent gets the text") func reach() {
        for to in ["ci", "waiting", "starting"] { #expect(answerReach(AnswerWindow(askAt: noon, resumeTo: to)) != nil, "\(to)") }
        for to in ["building", "verifying", nil] { #expect(answerReach(AnswerWindow(askAt: noon, resumeTo: to)) == nil) }
    }
}
