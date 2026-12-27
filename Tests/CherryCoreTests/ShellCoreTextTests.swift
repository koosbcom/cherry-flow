import Foundation
import Testing
@testable import CherryCore

// CF-219: every text BoardSnapshot.swift builds for the Board, Overview and menu bar panel goes through coreText.
// Hooks are scoped with withCoreText; tests never call CoreText.install.
@Suite struct ShellCoreTextTests {
    static let pt: CoreTextHook = { key, table in table == "Shell" ? "PT:" + key : key }

    @Test("CF-219 column names go through coreText, list names stay English") func columnNames() {
        let titles = withCoreText(Self.pt) { ListKind.allCases.map(\.title) }
        #expect(titles.allSatisfy { $0.hasPrefix("PT:") }, "\(titles)")
        #expect(ListKind(listName: "To Do") == .toDo && ListKind.toDo.rawValue == "To Do") // what card parsing matches
        #expect(ListKind.allCases.map(\.title) == ListKind.allCases.map(\.rawValue)) // English unchanged without a hook
    }

    @Test("CF-219 every task status goes through coreText") func statuses() {
        let phases: [Phase?] = [.starting, .building, .ci, .verifying, .deciding, .waiting, .asking, .approval, .done, .stopped, nil]
        let shown = withCoreText(Self.pt) {
            phases.flatMap { p in ListKind.allCases.map { taskStatus(p, in: $0) } } + [notPickedUp]
        }
        #expect(shown.allSatisfy { $0.hasPrefix("PT:") }, "\(shown.filter { !$0.hasPrefix("PT:") })")
        #expect(withCoreText(Self.pt) { taskStatus(.ci, in: .verifying, waitingForReviewer: true) } == "PT:Waiting for reviewer quota")
        #expect(withCoreText(Self.pt) { taskStatus(.unknown("odd"), in: .building) } == "odd") // the dispatcher's own word, shown as is
    }

    @Test("CF-219 every stuck reason goes through coreText") func stuckReasons() {
        withCoreText(Self.pt) {
            let missing = stuckReason(card("AAAA1111", desc: "Depends on: D5 deployed"), nil, list: .toDo, t3: nil, known: [], now: noon)
            let blocked = stuckReason(card("AAAA1111"), CardState(shortLink: "AAAA1111", phase: .building, blocked: 3), list: .building, t3: nil, known: [], now: noon)
            let silent = stuckReason(card("AAAA1111"), CardState(shortLink: "AAAA1111", phase: .building, phaseAt: ago(200), builder: "b"), list: .building,
                                     t3: T3Activity([T3Thread(id: "b", updatedAt: ago(45), active: true)]), known: [], now: noon)
            #expect(missing == "PT:Depends on a card that was not found")
            #expect(blocked == "PT:Blocked 3 times")
            #expect(silent == "PT:No activity for 45 min")
            let long = stuckReason(card("AAAA1111"), CardState(shortLink: "AAAA1111", phase: .building, phaseAt: ago(2000), builder: "b"), list: .building,
                                   t3: T3Activity([T3Thread(id: "b", updatedAt: ago(1234), active: true)]), known: [], now: noon)
            #expect(long == "PT:No activity for \(1234.formatted()) min") // the user's digits, not en_US_POSIX
        }
    }

    @Test("CF-219 the questions shown when a decision can't be read go through coreText") func decisionFallbacks() {
        let lists = [CardList(name: "Needs Sergio", cards: [card("AAAA1111")])]
        withCoreText(Self.pt) {
            let none = buildSnapshot(boardLists: lists, dispatcher: DispatcherData(), t3: nil, now: noon).decisions().first
            let unread = buildSnapshot(boardLists: lists, dispatcher: DispatcherData(), t3: nil, unread: ["id-AAAA1111"], now: noon).decisions().first
            #expect(none?.question.hasPrefix("PT:") == true)
            #expect(unread?.question.hasPrefix("PT:") == true)
            if case .no(let why)? = none?.answer { #expect(why.hasPrefix("PT:")) } else { Issue.record("expected .no, got \(String(describing: none?.answer))") }
        }
    }
}
