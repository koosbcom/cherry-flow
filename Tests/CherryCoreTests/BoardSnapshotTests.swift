import Foundation
import Testing
@testable import CherryCore

@Suite struct BoardSnapshotTests {
    @Test("T12 maps lists to columns") func columns() {
        let names = ["Backlog", "To Do", "Ready", "Building", "Verifying", "Needs Sergio", "Done", "Discarded"]
        let lists = names.enumerated().map { i, n in CardList(name: n, cards: [card("CARD000\(i)")]) }
        let s = buildSnapshot(boardLists: lists, dispatcher: DispatcherData(), t3: nil, now: noon)
        #expect(s.columns().map(\.kind.rawValue) == ["To Do", "Ready", "Building", "Verifying", "Needs you", "Done"])
        #expect(s.columns().map(\.tasks.count) == [1, 1, 1, 1, 1, 1])
        #expect(s.tasks(in: .backlog).map(\.shortLink) == ["CARD0000"] && s.tasks(in: .discarded).map(\.shortLink) == ["CARD0007"])
    }

    @Test("CF-511 indexed board matches the previous projection")
    func indexedProjection() {
        let snapshot = projectionFixture()
        for (project, topic): (String?, String?) in [
            (nil, nil), ("Orchard", nil), (nil, "Shared"), ("Harbor", "Shared"),
            ("Harbor", "Missing"), ("Missing", nil)
        ] {
            expectProjection(snapshot, project: project, topic: topic)
        }
        expectProjection(BoardSnapshot(), project: nil, topic: nil)
    }

    @Test("CF-511 repeated project selection reuses the indexed column buffers")
    func reusesProjection() throws {
        var snapshot = projectionFixture()
        let cards = snapshot.tasks
        snapshot.tasks = (0..<200).flatMap { index in
            cards.map { original in
                var task = original
                task.id += "-\(index)"
                return task
            }
        }
        let projection = BoardProjection(snapshot: snapshot)
        let first = projection.selection(project: "Orchard")
        let firstReady = try #require(first.columns.first { $0.kind == .ready })
        #expect(firstReady.tasks.count == 400)

        for _ in 0..<10 {
            let other = projection.selection(project: "Harbor")
            #expect(other.columns.flatMap(\.tasks).allSatisfy { $0.project == "Harbor" })
            let back = projection.selection(project: "Orchard")
            let backReady = try #require(back.columns.first { $0.kind == .ready })
            // Both arrays are alive, so equal addresses prove that selection did not rebuild the card buffer.
            #expect(sharesStorage(firstReady.tasks, backReady.tasks))
        }
    }

    @Test("CF-511 A to B to A across a refresh displays the latest cards and status")
    func selectionDuringRefresh() throws {
        var snapshot = projectionFixture()
        let first = BoardProjection(snapshot: snapshot)
        let a = first.selection(project: "Orchard", topic: "Shared")
        let b = first.selection(project: "Harbor")
        #expect(a.topic == "Shared")
        #expect(b.topic == nil)

        let old = try #require(snapshot.tasks.first { $0.shortLink == "READY001" })
        let changed = try #require(snapshot.tasks.firstIndex { $0.id == old.id })
        snapshot.tasks[changed].status = "New status"
        let current = BoardProjection(snapshot: snapshot)
        let refreshedB = current.refreshing(b)
        #expect(refreshedB.project == "Harbor")
        #expect(refreshedB.columns == snapshot.columns(project: "Harbor"))

        let back = current.selection(project: "Orchard")
        #expect(back.project == "Orchard")
        #expect(back.topic == nil)
        #expect(back.columns == snapshot.columns(project: "Orchard"))
        #expect(back.columns.flatMap(\.tasks).first { $0.id == old.id }?.status == "New status")
        #expect(a.columns.flatMap(\.tasks).first { $0.id == old.id }?.status == old.status)

        snapshot.tasks[changed].list = .discarded
        let moved = BoardProjection(snapshot: snapshot).refreshing(a)
        #expect(moved.project == "Orchard")
        #expect(moved.topic == nil)
        #expect(moved.columns == snapshot.columns(project: "Orchard"))
        expectProjection(snapshot, project: "Orchard", topic: nil)
    }

    private func projectionFixture() -> BoardSnapshot {
        let ready = [
            card("READY001", "[Orchard] First", desc: "Topic: Shared"),
            card("READY002", "[Harbor] Second", desc: "Topic: Shared"),
            card("READY003", "[Orchard] Third", desc: "Topic: Alpha")
        ]
        let lists = [
            CardList(name: "Ready", cards: ready),
            CardList(name: "To Do", cards: [card("TODO0001", "[Harbor] Untagged")]),
            CardList(name: "Building", cards: [card("ACTIVE01", "[Harbor] Active", desc: "Topic: Zulu")]),
            CardList(name: "Backlog", cards: [card("BACKLOG1", "[Orchard] Later", desc: "Topic: Hidden")]),
            CardList(name: "Discarded", cards: [card("DROPPED1", "[Harbor] Dropped", desc: "Topic: Hidden")])
        ]
        let dispatcher = DispatcherData(cards: ["id-ACTIVE01": CardState(shortLink: "ACTIVE01", phase: .building)])
        return buildSnapshot(boardLists: lists, dispatcher: dispatcher, t3: nil, now: noon)
    }

    private func expectProjection(_ snapshot: BoardSnapshot, project: String?, topic: String?) {
        let projection = BoardProjection(snapshot: snapshot)
        let selection = projection.selection(project: project, topic: topic)
        let expectedTopics = Set(snapshot.tasks.compactMap { task -> String? in
            guard ListKind.columns.contains(task.list), project == nil || task.project == project,
                  let name = task.topic else { return nil }
            return "\(task.project)|\(name)"
        }).sorted()
        #expect(selection.topics.map { "\($0.project)|\($0.name)" } == expectedTopics)
        #expect(selection.columns == snapshot.columns(project: project, topic: topic))
        #expect(projection.boardCount(project: project) == snapshot.columns(project: project).reduce(0) { $0 + $1.tasks.count })
        #expect(projection.runningCount(project: project) == snapshot.running(project: project).count)
        for list in [ListKind.backlog, .discarded] {
            #expect(projection.otherCount(in: list, project: project) == snapshot.tasks(in: list, project: project).count)
        }
    }

    private func sharesStorage(_ a: [TaskItem], _ b: [TaskItem]) -> Bool {
        a.withUnsafeBufferPointer { a in
            b.withUnsafeBufferPointer { b in a.baseAddress == b.baseAddress }
        }
    }

    @Test("T13 Done keeps seven days") func doneWindow() {
        let day = 24.0 * 60
        // The second card was touched today, but the dispatcher finished it 8 days ago.
        let lists = [CardList(name: "Done", cards: [card("RECENT01", active: ago(6 * day)), card("OLDCARD1", active: noon)])]
        let d = DispatcherData(cards: ["id-OLDCARD1": CardState(shortLink: "OLDCARD1", phase: .done, doneAt: ago(8 * day))])
        #expect(buildSnapshot(boardLists: lists, dispatcher: d, t3: nil, now: noon).tasks(in: .done).map(\.shortLink) == ["RECENT01"])
    }

    @Test("T14 frozen cards are not running") func frozen() {
        let d = DispatcherData(cards: ["id-AAAA1111": CardState(shortLink: "AAAA1111", phase: .stopped)])
        let s = buildSnapshot(boardLists: [CardList(name: "Building", cards: [card("AAAA1111")])], dispatcher: d, t3: nil, now: noon)
        #expect(s.running().isEmpty)
        #expect(s.tasks(in: .building).map(\.status) == ["Frozen"])
    }

    @Test("T15 project filter applies to running") func projectFilter() {
        let cards = [card("AAAA1111", "[Storefront] One"), card("BBBB2222", "[Billing] Two"), card("CCCC3333", "[Storefront] Three")]
        let states = Dictionary(uniqueKeysWithValues: cards.map { ($0.id, CardState(shortLink: $0.shortLink, phase: .building, phaseAt: ago(3))) })
        let s = buildSnapshot(boardLists: [CardList(name: "Building", cards: cards)], dispatcher: DispatcherData(cards: states), t3: nil, now: noon)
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
        let snapshot = buildSnapshot(boardLists: [CardList(name: "Verifying", cards: cards)], dispatcher: DispatcherData(cards: states), t3: activity, now: noon)
        #expect(snapshot.running().map(\.status) == [
            "Waiting for reviewer quota", "Waiting for CI", "Waiting for reviewer quota", "Second model reviewing",
            "Preparing another review", "Waiting for CI",
        ])
        #expect(snapshot.stuck().isEmpty)
    }
}
