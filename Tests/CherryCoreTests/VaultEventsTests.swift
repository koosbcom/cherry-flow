import Foundation
import Testing
@testable import CherryCore

// Step 8, Part D (R160–R165): which vault events Cherry Flow writes, worked out from what it already reads.

private func input(_ id: String = "CF-301", list: ListKind? = .verifying, phase: Phase? = .verifying, events: [PhaseEvent] = [],
                   ledger: [LedgerFinding] = [], head: String? = "c10ed88aa") -> VaultCardInput {
    VaultCardInput(id: id, project: "Storefront", title: "Save the cart", feature: "Saved cart", repo: "acme/storefront",
                   pr: "https://github.com/acme/storefront/pull/12", phase: phase, list: list, created: ago(600), started: ago(300),
                   done: list == .done ? ago(1) : nil, head: head, ledger: ledger, events: events)
}
private func f(_ id: String, _ status: String, _ round: Int) -> LedgerFinding { LedgerFinding(id: id, text: "x", status: status, round: round, file: nil) }

@Suite struct VaultEventsTests {
    @Test("R161 a verdict out of verifying: FAIL back to building, PASS on to approval or done; a review still running waits") func verdicts() {
        let e = history("CF-301", [(60, .building), (50, .verifying), (40, .building), (30, .verifying), (20, .approval), (10, .verifying)])
        #expect(reviewVerdicts(card: "CF-301", events: e) == ["FAIL", "PASS"])
    }

    @Test("R140 the first look is a baseline: what is there already makes no event") func baseline() {
        var w = VaultWatch()
        let done = input("CF-300", list: .done, phase: .done, events: history("CF-300", [(9, .verifying), (8, .done)]))
        #expect(vaultEvents(&w, cards: [done, input()], now: noon).isEmpty)
        #expect(w.started)
        #expect(vaultEvents(&w, cards: [done, input()], now: noon).isEmpty)
    }

    @Test("R161 each finished review round appends one facts line; one event per round") func reviewRounds() throws {
        var w = VaultWatch(); _ = vaultEvents(&w, cards: [input(events: history("CF-301", [(60, .building)]))], now: noon)
        let ev = history("CF-301", [(60, .building), (50, .verifying), (40, .building), (30, .verifying), (20, .building)])
        let out = vaultEvents(&w, cards: [input(phase: .building, events: ev, ledger: [f("F1", "fixed", 1), f("F2", "open", 1), f("F3", "open", 2)])], now: noon)
        #expect(out.map(\.id) == ["CF-301/review/1", "CF-301/review/2"])
        #expect(out.map(\.message) == ["CF-301: review round 1 FAIL", "CF-301: review round 2 FAIL"])
        guard case .card(let facts) = try #require(out.last?.changes.first) else { Issue.record("no card change"); return }
        #expect(facts.reviews.map(\.round) == [1, 2])
        #expect(facts.reviews[1] == VaultReviewLine(round: 2, head: "c10ed88aa", verdict: "FAIL", open: ["F2", "F3"], fixed: ["F1"], new: ["F3"]))
        #expect(vaultEvents(&w, cards: [input(phase: .building, events: ev)], now: noon).isEmpty)
    }

    @Test("R160/R163 a card done writes its note and the index, asks for a digest, and logs a merge he made") func cardDone() throws {
        var w = VaultWatch(); _ = vaultEvents(&w, cards: [input(list: .needsYou, phase: .approval)], now: noon)
        let ev = history("CF-301", [(50, .verifying), (40, .approval), (1, .done)])
        let out = vaultEvents(&w, cards: [input(list: .done, phase: .done, events: ev)], now: noon)
        let done = try #require(out.first { $0.id == "CF-301/done" })
        #expect(done.message == "CF-301: done")
        #expect(done.changes.contains { if case .index(_, let d) = $0 { return d == ["CF-301"] }; return false })
        #expect(done.changes.contains { if case .log(let line, "CF-301/merged") = $0 { return line.contains("merged by Sergio") }; return false })
        #expect(w.digests == ["CF-301"])
        #expect(vaultEvents(&w, cards: [input(list: .done, phase: .done, events: ev)], now: noon).filter { $0.id == "CF-301/done" }.isEmpty)
    }

    @Test("R143 a discarded card's note is marked, never deleted") func discarded() throws {
        var w = VaultWatch(); _ = vaultEvents(&w, cards: [input(list: .toDo, phase: nil)], now: noon)
        let out = vaultEvents(&w, cards: [input(list: .discarded, phase: .stopped)], now: noon)
        guard case .card(let facts) = try #require(out.first?.changes.first) else { Issue.record("no card change"); return }
        #expect(out.first?.id == "CF-301/discarded" && facts.discarded)
    }

    @Test("R162 a created feature writes its note, a note per card and the index") func created() {
        let d = Deliverable(project: "Storefront", feature: "Saved cart", name: "Saved cart", promise: "People find their cart again.")
        let e = featureCreatedEvent(d, cards: [("CF-301", "Save the cart", "acme/storefront"), ("CF-302", "Show the cart", "acme/web")], index: [VaultIndexFeature(name: "Saved cart", status: "Planned")], at: noon)
        #expect(e.id == "feature/\(d.id)/created" && e.message == "Saved cart: feature created")
        #expect(e.changes.filter { if case .card = $0 { return true }; return false }.count == 2)
        #expect(e.changes.contains { if case .feature(let f) = $0 { return f.cards == ["CF-301", "CF-302"] }; return false })
    }

    @Test("R163 his approvals each append one line to the decisions log, with a stable id") func approvals() {
        let a = answerEvent(project: "Storefront", card: "CF-301", option: "Fix only these", text: "Only F3", at: noon, seq: 2)
        #expect(a.id == "CF-301/answer/2" && a.message == "CF-301: answered")
        let d = Deliverable(project: "Storefront", feature: "Saved cart", name: "Saved cart")
        let s = stageEvent(d, kind: .dev, approved: false, text: "Empty on staging", round: 1, at: noon)
        #expect(s.id == "stage/\(d.id)/dev/1/rejected" && s.message == "Saved cart: dev rejected")
        let l = lockEvent(project: "Storefront", feature: "Saved cart", draft: "f1", at: noon)
        #expect(l.id == "lock/f1" && l.message == "Saved cart: deliverable locked")
        for e in [a, s, l] { #expect(e.changes.contains { if case .log = $0 { return true }; return false }) }
    }

    @Test("R165 the digest prompt asks for at most 120 words, and a longer reply is cut") func digest() {
        let facts = VaultCardFacts(id: "CF-301", project: "Storefront", title: "Save the cart", feature: "Saved cart", repo: "acme/storefront", pr: nil, phase: "done",
                                   created: nil, started: nil, done: nil, reviews: [], decisions: [], discarded: false)
        #expect(digestPrompt(facts: facts, cardText: "Topic: Saved cart").contains("at most 120 words"))
        #expect(digestText(String(repeating: "word ", count: 200)).split(separator: " ").count == 120)
    }
}
