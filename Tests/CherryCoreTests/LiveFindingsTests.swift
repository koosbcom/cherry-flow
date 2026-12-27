import Foundation
import Testing
@testable import CherryCore

/// Found while checking the app against a live board.
@Suite struct LiveFindingsTests {
    @Test("findings read as plain text") func plainText() {
        let d = classify(ask: "Verifier failed it 3 times. Latest findings:\n1. [specs/cart.md:18](/Users/someone/dev/specs/cart.md:18) **AC1** `total` is wrong.", pr: nil)
        #expect(d.reason == "Verifier failed it 3 times. Latest findings:\n1. specs/cart.md:18 AC1 total is wrong.")
    }

    @Test("a ticket at the start of the title is the topic") func ticket() {
        let lists = [CardList(name: "To Do", cards: [card("AAAA1111", "[Storefront] WEB-34: keep the cart"), card("BBBB2222", "[Storefront] WEB-34 E2 — totals"), card("CCCC3333", "[Storefront] D4 — setup"),
                                                       card("DDDD4444", "[Storefront] Follow up on WEB-34"), card("EEEE5555", "[Storefront] WEB-34: search", labels: ["Search"]), card("FFFF6666", "[Storefront] WEB-34: cards", desc: "Topic: Payments")])]
        let s = buildSnapshot(boardLists: lists, dispatcher: DispatcherData(), t3: nil, now: noon)
        #expect(s.tasks.map(\.topic) == ["WEB-34", "WEB-34", nil, nil, "Search", "Payments"])
    }

    @Test("shows when the working thread last did something") func activity() {
        let state = CardState(shortLink: "AAAA1111", phase: .verifying, builder: "b", verifier: "v")
        let t3 = T3Activity([T3Thread(id: "b", updatedAt: ago(50), active: false), T3Thread(id: "v", updatedAt: ago(2), active: true)])
        func last(_ t3: T3Activity?) -> Date? { buildSnapshot(boardLists: [CardList(name: "Verifying", cards: [card("AAAA1111")])], dispatcher: DispatcherData(cards: ["id-AAAA1111": state]), t3: t3, now: noon).tasks[0].lastActivity }
        #expect(last(t3) == ago(2) && last(nil) == nil)
    }

    @Test("old stage names are dropped from titles") func stages() {
        #expect(parseTitle("[Storefront] Audit packages · waiting review").title == "Audit packages")
        #expect(parseTitle("[Storefront] Cart · totals and tax").title == "Cart · totals and tax")
    }

    @Test("a ready card in a repo nobody serves is not about to start") func notServed() {
        let lists = [CardList(name: "Ready", cards: [card("AAAA1111", desc: "Type: fix\nRepo: acme/storefront · Path: x"), card("BBBB2222", desc: "Repo: acme/frozen"), card("CCCC3333")])]
        func statuses(_ repos: Set<String>?) -> [String] { buildSnapshot(boardLists: lists, dispatcher: DispatcherData(), t3: nil, repos: repos, now: noon).tasks.map(\.status) }
        #expect(statuses(["acme/storefront"]) == ["Starts next", "Not picked up", "Not picked up"])
        #expect(statuses(nil) == ["Starts next", "Starts next", "Starts next"])
    }
}
