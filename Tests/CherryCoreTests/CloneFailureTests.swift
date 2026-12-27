import Foundation
import Testing
@testable import CherryCore

@Suite struct CloneFailureTests {
    private let repo = "example/garden"
    private let issue = "Run gh auth setup-git so Git can use gh to authenticate pushes."

    @Test("AC1 a card with three clone failures appears in Needs you")
    func escalatesAfterThree() throws {
        let task = try cardWithFailures(3)
        #expect(task.list == .needsYou)
        #expect(task.status == "Clone failed")
        #expect(!task.running)
    }

    @Test("AC2 the card and its attention entry show the clone cause and command")
    func showsCause() throws {
        let snapshot = try snapshotWithFailures(3)
        let decision = try #require(snapshot.decisions.first)
        #expect(decision.question == "Clone failed")
        #expect(decision.reason.contains("gh auth setup-git"))
        #expect(decision.ask == nil)
    }

    @Test("AC3 clearing the clone failure restores the running card")
    func resumesAutomatically() throws {
        let before = try cardWithFailures(4)
        #expect(before.list == .needsYou)
        let task = card("garden", desc: "Repo: " + repo)
        let dispatcher = DispatcherData(cards: [task.id: CardState(shortLink: task.shortLink, repo: repo, phase: .building)])
        let snapshot = buildSnapshot(boardLists: [CardList(name: "Building", cards: [task])], dispatcher: dispatcher, t3: nil, now: noon)
        #expect(snapshot.tasks.first?.list == .building)
        #expect(snapshot.tasks.first?.running == true)
        #expect(snapshot.decisions.isEmpty)
    }

    @Test("AC5 the first two failures keep the card in Ready")
    func staysReadyBelowThreshold() throws {
        for count in 1...2 {
            let task = try cardWithFailures(count)
            #expect(task.list == .ready)
            #expect(task.status == "Starts next")
        }
    }

    private func cardWithFailures(_ count: Int) throws -> TaskItem {
        try #require(try snapshotWithFailures(count).tasks.first)
    }

    private func snapshotWithFailures(_ count: Int) throws -> BoardSnapshot {
        let task = card("garden", desc: "Repo: " + repo)
        let raw = ["cloneFailures": [task.id: ["repo": repo, "count": count, "cause": issue] as [String: Any]]]
        let failures = try loadCloneFailures(JSONSerialization.data(withJSONObject: raw))
        return buildSnapshot(boardLists: [CardList(name: "Ready", cards: [task])],
                             dispatcher: DispatcherData(cloneFailures: failures), t3: nil, now: noon)
    }
}
