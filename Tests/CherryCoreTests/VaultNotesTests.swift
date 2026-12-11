import Foundation
import Testing
@testable import CherryCore

// Step 8, Part A (R130–R136): the notes Cherry Flow owns in a project vault. Every name here is invented.

private let day = noon

private func facts(reviews: [VaultReviewLine] = [], decisions: [String] = [], phase: String = "building", discarded: Bool = false) -> VaultCardFacts {
    VaultCardFacts(id: "CF-301", project: "Storefront", title: "Save the cart", feature: "Saved cart", repo: "acme/storefront",
                   pr: "https://github.com/acme/storefront/pull/12", phase: phase, created: ago(600), started: ago(300), done: nil,
                   reviews: reviews, decisions: decisions, discarded: discarded)
}

@Suite struct VaultNotesTests {
    @Test("R131 a card note is the same bytes for the same facts, and marks itself as generated") func deterministic() {
        let a = cardNote(existing: nil, facts: facts(), on: day), b = cardNote(existing: nil, facts: facts(), on: day)
        #expect(a == b)
        #expect(a.hasPrefix("---\nid: CF-301\nproject: Storefront\ngenerated: true\ngenerator: cherry-flow\n"))
        #expect(a.contains("updated: 2026-12-08\n"))
        #expect(a.contains("Cherry Flow rewrites this note"))
        #expect(a.contains("[[Features/Saved cart]]"))
        #expect(a.contains("<!-- cherry-flow:begin digest -->") && a.contains("<!-- cherry-flow:end digest -->"))
    }

    @Test("R132 review log: one line per round with head, verdict and finding ids") func reviewLog() {
        let r = [VaultReviewLine(round: 1, head: "c10ed88aa", verdict: "FAIL", open: ["F1", "F2"], fixed: [], new: ["F1", "F2"]),
                 VaultReviewLine(round: 2, head: "d20ee99bb", verdict: "PASS", open: [], fixed: ["F1", "F2"], new: [])]
        let note = cardNote(existing: nil, facts: facts(reviews: r), on: day)
        #expect(note.contains("- Round 1 · c10ed88 · FAIL · open F1, F2 · new F1, F2\n"))
        #expect(note.contains("- Round 2 · d20ee99 · PASS · fixed F1, F2\n"))
    }

    @Test("R132 a rewritten card note keeps the digest that is there") func keepsDigest() {
        var first = cardNote(existing: nil, facts: facts(), on: day)
        first = replaceBlock(in: first, name: "digest", with: "The cart is saved per account.").text
        let again = cardNote(existing: first, facts: facts(phase: "done"), on: day)
        #expect(again.contains("The cart is saved per account."))
        #expect(again.contains("Phase: done"))
    }

    @Test("R143 a discarded card's note says so in its frontmatter") func discarded() {
        #expect(cardNote(existing: nil, facts: facts(discarded: true), on: day).contains("status: discarded\n"))
    }

    @Test("R133 a feature note lists stages with pins and its cards in plan order") func featureNoteStages() {
        let f = VaultFeatureFacts(id: "dl-1", project: "Storefront", name: "Saved cart", promise: "People find their cart again.",
                                  scenarios: ["S1 I log in on my phone, I see my cart"], outOfScope: ["Guest carts"], estimate: "6–9 h",
                                  stages: [VaultStageLine(kind: "local", status: "approved", pins: ["acme/storefront@abc1234"], link: "http://localhost:3000", at: ago(30), reason: nil),
                                           VaultStageLine(kind: "dev", status: "skipped", pins: [], link: nil, at: nil, reason: "No dev environment for this")],
                                  cards: ["CF-301", "CF-302"])
        let note = featureNote(facts: f, on: day)
        #expect(note.contains("## Stages"))
        #expect(note.contains("- local · approved · acme/storefront@abc1234 · http://localhost:3000"))
        #expect(note.contains("- dev · skipped · No dev environment for this"))
        let a = note.range(of: "[[Cards/CF-301]]")!, b = note.range(of: "[[Cards/CF-302]]")!
        #expect(a.lowerBound < b.lowerBound)
    }

    @Test("R135/R130 the index block is replaced, and every line outside it is kept") func indexKeepsOwnLines() {
        let mine = "# Storefront\n\nMy own words.\n\n<!-- cherry-flow:begin index -->\nold\n<!-- cherry-flow:end index -->\n\nMore of mine.\n"
        let r = replaceBlock(in: mine, name: "index", with: indexBlock(features: [VaultIndexFeature(name: "Saved cart", status: "In progress")], doneCards: ["CF-300"]))
        #expect(!r.appended)
        #expect(r.text.hasPrefix("# Storefront\n\nMy own words.\n\n<!-- cherry-flow:begin index -->\n"))
        #expect(r.text.hasSuffix("<!-- cherry-flow:end index -->\n\nMore of mine.\n"))
        #expect(r.text.contains("[[Features/Saved cart]] · In progress") && r.text.contains("[[Cards/CF-300]]") && !r.text.contains("\nold\n"))
    }

    @Test("R136 broken markers are not guessed at: a fresh block goes at the end") func brokenMarkers() {
        let broken = "# Notes\n<!-- cherry-flow:begin index -->\nhalf a block, no end\n"
        let r = replaceBlock(in: broken, name: "index", with: "new")
        #expect(r.appended)
        #expect(r.text.hasPrefix(broken))
        #expect(r.text.hasSuffix("\n<!-- cherry-flow:begin index -->\nnew\n<!-- cherry-flow:end index -->\n"))
    }

    @Test("R134 the decisions log only appends, and an event id is never appended twice") func decisionsLog() throws {
        let line = decisionLine(at: Date(timeIntervalSince1970: 1_796_731_260), card: "CF-301", what: "answered: Fix only these", text: String(repeating: "x", count: 200), id: "CF-301/answer/1", zone: TimeZone(identifier: "UTC")!)
        #expect(line.hasPrefix("- 2026-12-08 12:01 · CF-301 · answered: Fix only these — "))
        #expect(line.hasSuffix(" %%CF-301/answer/1%%"))
        #expect(line.components(separatedBy: " — ")[1].filter { $0 == "x" }.count == 140)
        let once = try #require(appendLogLine(to: "# Decisions log\n", line: line, id: "CF-301/answer/1"))
        #expect(once == "# Decisions log\n" + line + "\n")
        #expect(appendLogLine(to: once, line: line, id: "CF-301/answer/1") == nil)
        #expect(appendLogLine(to: "no newline at end", line: "- a %%x%%", id: "x") == "no newline at end\n- a %%x%%\n")
    }
}
