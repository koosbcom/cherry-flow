import Foundation
import Testing
@testable import CherryCore

/// On Cherry Flow a card's id is CF-<n>, and New feature links cards as `D1 CF-210`. Imported cards keep their old short link.
@Suite struct DependsOnCFTests {
    @Test("R77.a Depends on reads CF ids as well as short links") func parses() {
        #expect(dependencies("Depends on: D1 CF-210 merged, D2 abcdEFGH merged") == ["CF-210", "abcdEFGH"])
        #expect(dependencies("Depends on: none") == [])
    }

    func cherry(_ seq: Int, short: String? = nil, desc: String = "") -> TrelloCard {
        TrelloCard(id: "CF-\(seq)", shortLink: short ?? "CF-\(seq)", name: "[Storefront] Card \(seq)", desc: desc, labels: [], lastActivity: noon)
    }

    @Test("R77.b a To Do card can start only once the card named by its CF id is done") func moving() {
        let base = cherry(5, short: "abcdEFGH"), waiting = cherry(9, desc: "Repo: o/r\nDepends on: D1 CF-5 merged\nTopic: Upload")
        func stage(_ baseList: String) -> CardStage? {
            featureCards([TrelloList(name: baseList, cards: [base]), TrelloList(name: "To Do", cards: [waiting])], dispatcher: DispatcherData(cards: [:])).first { $0.id == "CF-9" }?.seen.stage
        }
        #expect(stage("Ready") == .resting)
        #expect(stage("Done") == .moving)
    }

    @Test("R77.c a dependency named by CF id is known; an unknown one is reported") func known() {
        let base = cherry(5, short: "abcdEFGH")
        func stuck(_ desc: String) -> String? {
            buildSnapshot(trello: [TrelloList(name: "To Do", cards: [cherry(9, desc: desc)]), TrelloList(name: "Ready", cards: [base])], dispatcher: DispatcherData(cards: [:]), t3: nil, now: noon).tasks.first { $0.id == "CF-9" }?.stuck
        }
        #expect(stuck("Repo: o/r\nDepends on: D1 CF-5 merged") == nil)
        #expect(stuck("Repo: o/r\nDepends on: D1 CF-77 merged") == "Depends on a card that was not found")
    }
}
