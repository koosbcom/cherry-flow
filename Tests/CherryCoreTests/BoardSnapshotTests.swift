import Foundation
import Testing
@testable import CherryCore

@Suite struct BoardSnapshotTests {
    @Test("T12 maps lists to columns") func columns() {
        let names = ["Backlog", "To Do", "Ready", "Building", "Verifying", "Needs Sergio", "Done", "Discarded"]
        let lists = names.enumerated().map { i, n in TrelloList(name: n, cards: [card("CARD000\(i)")]) }
        let s = buildSnapshot(trello: lists, dispatcher: DispatcherData(), t3: nil, now: noon)
        #expect(s.columns().map(\.kind.rawValue) == ["To Do", "Ready", "Building", "Verifying", "Needs you", "Done"])
        #expect(s.columns().map(\.tasks.count) == [1, 1, 1, 1, 1, 1])
        #expect(s.tasks(in: .backlog).map(\.shortLink) == ["CARD0000"] && s.tasks(in: .discarded).map(\.shortLink) == ["CARD0007"])
    }

    @Test("T13 Done keeps seven days") func doneWindow() {
        let day = 24.0 * 60
        // The second card was touched today, but the dispatcher finished it 8 days ago.
        let lists = [TrelloList(name: "Done", cards: [card("RECENT01", active: ago(6 * day)), card("OLDCARD1", active: noon)])]
        let d = DispatcherData(cards: ["id-OLDCARD1": CardState(shortLink: "OLDCARD1", phase: .done, doneAt: ago(8 * day))])
        #expect(buildSnapshot(trello: lists, dispatcher: d, t3: nil, now: noon).tasks(in: .done).map(\.shortLink) == ["RECENT01"])
    }

    @Test("T14 frozen cards are not running") func frozen() {
        let d = DispatcherData(cards: ["id-AAAA1111": CardState(shortLink: "AAAA1111", phase: .stopped)])
        let s = buildSnapshot(trello: [TrelloList(name: "Building", cards: [card("AAAA1111")])], dispatcher: d, t3: nil, now: noon)
        #expect(s.running().isEmpty)
        #expect(s.tasks(in: .building).map(\.status) == ["Frozen"])
    }

    @Test("T15 project filter applies to running") func projectFilter() {
        let cards = [card("AAAA1111", "[Storefront] One"), card("BBBB2222", "[Billing] Two"), card("CCCC3333", "[Storefront] Three")]
        let states = Dictionary(uniqueKeysWithValues: cards.map { ($0.id, CardState(shortLink: $0.shortLink, phase: .building, phaseAt: ago(3))) })
        let s = buildSnapshot(trello: [TrelloList(name: "Building", cards: cards)], dispatcher: DispatcherData(cards: states), t3: nil, now: noon)
        #expect(s.running().count == 3)
        #expect(s.running(project: "Billing").map(\.title) == ["Two"])
    }

    @Test("Reviewer quota waits stay visible with their own status") func reviewerWaits() throws {
        let states = try loadState(json(#"""
        {"cards":{
          "id-CARD0001":{"shortLink":"CARD0001","phase":"ci","reviewerNoted":true},
          "id-CARD0002":{"shortLink":"CARD0002","phase":"ci"},
          "id-CARD0003":{"shortLink":"CARD0003","phase":"verifying","limitNoted":true,"verifier":"thread:v"},
          "id-CARD0004":{"shortLink":"CARD0004","phase":"verifying","limitNoted":false,"reviewerNoted":true},
          "id-CARD0005":{"shortLink":"CARD0005","phase":"ci","head":"abc","verifiedHead":"abc"},
          "id-CARD0006":{"shortLink":"CARD0006","phase":"ci","head":"new","verifiedHead":"abc"}
        }}
        """#))
        let cards = (1...6).map { card("CARD000\($0)") }
        let activity = T3Activity([T3Thread(id: "thread:v", updatedAt: ago(45), active: false)])
        let snapshot = buildSnapshot(trello: [TrelloList(name: "Verifying", cards: cards)], dispatcher: DispatcherData(cards: states), t3: activity, now: noon)
        #expect(snapshot.running().map(\.status) == [
            "Waiting for reviewer quota", "Waiting for CI", "Waiting for reviewer quota", "Second model reviewing",
            "Preparing another review", "Waiting for CI",
        ])
        #expect(snapshot.stuck().isEmpty)
    }
}
