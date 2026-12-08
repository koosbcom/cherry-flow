import Foundation
import Testing
@testable import CherryCore

/// Found while checking the app against a live board.
@Suite struct LiveFindingsTests {
    @Test("findings read as plain text") func plainText() {
        let d = classify(ask: "Verifier failed it 3 times. Latest findings:\n1. [specs/cart.md:18](/Users/someone/dev/specs/cart.md:18) **AC1** `total` is wrong.", pr: nil)
        #expect(d.reason == "Verifier failed it 3 times. Latest findings:\n1. specs/cart.md:18 AC1 total is wrong.")
    }

    @Test("old stage names are dropped from titles") func stages() {
        #expect(parseTitle("[Storefront] Audit packages · waiting review").title == "Audit packages")
        #expect(parseTitle("[Storefront] Cart · totals and tax").title == "Cart · totals and tax")
    }

    @Test("a ready card in a repo nobody serves is not about to start") func notServed() {
        let lists = [TrelloList(name: "Ready", cards: [card("AAAA1111", desc: "Type: fix\nRepo: acme/storefront · Path: x"), card("BBBB2222", desc: "Repo: acme/frozen"), card("CCCC3333")])]
        func statuses(_ repos: Set<String>?) -> [String] { buildSnapshot(trello: lists, dispatcher: DispatcherData(), t3: nil, repos: repos, now: noon).tasks.map(\.status) }
        #expect(statuses(["acme/storefront"]) == ["Starts next", "Not picked up", "Not picked up"])
        #expect(statuses(nil) == ["Starts next", "Starts next", "Starts next"])
    }
}
