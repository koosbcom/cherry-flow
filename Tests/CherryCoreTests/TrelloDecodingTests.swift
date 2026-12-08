import Foundation
import Testing
@testable import CherryCore

@Suite struct TrelloDecodingTests {
    @Test func decodesListsAndComments() throws {
        let lists = try decodeLists(json(#"[{"id":"l1","name":"To Do","cards":[{"id":"c1","shortLink":"AAAA1111","name":"[Storefront] A","desc":"Topic: X","labels":[{"name":"aging","color":"red"},{"name":""}],"dateLastActivity":"2026-12-08T11:30:00.000Z"}]},{"id":"l2","name":"Empty"}]"#))
        #expect(lists == [TrelloList(name: "To Do", cards: [TrelloCard(id: "c1", shortLink: "AAAA1111", name: "[Storefront] A", desc: "Topic: X", labels: ["aging"], lastActivity: ago(30))]), TrelloList(name: "Empty", cards: [])])
        #expect(try decodeComments(json(#"[{"date":"2026-12-08T11:00:00.000Z","data":{"text":"hello","card":{}}}]"#)) == [TrelloComment(at: ago(60), text: "hello")])
    }

    @Test func readsDates() {
        #expect(isoDate("1970-01-01T00:00:00Z") == Date(timeIntervalSince1970: 0))
        #expect(isoDate("2028-02-29T23:59:59.500Z") == Date(timeIntervalSince1970: 1_835_481_599.5))
        for bad in ["", "2026-12-08", "2026-13-08T11:00:00Z", "2026-12-08T11:00:00+01:00", "2026-12-08T11:00:00.xZ"] { #expect(isoDate(bad) == nil) }
    }
}
