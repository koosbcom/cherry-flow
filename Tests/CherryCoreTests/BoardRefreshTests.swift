import Foundation
import Observation
import Synchronization
import Testing
@testable import CherryCore

@Suite struct BoardRefreshTests {
    private func inputs(_ lists: [TrelloList], dispatcher: DispatcherData = DispatcherData(), activity: T3Activity? = nil) -> BoardRefreshInputs {
        BoardRefreshInputs(lists: lists, dispatcher: dispatcher, activity: activity, comments: [:], unread: [],
                           repos: nil, features: [:], resolved: [], verdicts: [:])
    }

    @Test func equivalentTicksAndExternalMoves() throws {
        var refresh = BoardRefresh()
        let task = card("fixture")
        let ready = [TrelloList(name: ListKind.ready.rawValue, cards: [task])]
        let firstUpdate = refresh.refresh(inputs(ready), now: noon)
        let first = try #require(firstUpdate)
        #expect(first.snapshot.columns().first { $0.kind == .ready }?.tasks.map(\.id) == [task.id])
        for seconds in stride(from: 10, through: 60, by: 10) {
            let nextRead = inputs([TrelloList(name: "Ready", cards: [card("fixture")])])
            #expect((refresh.refresh(nextRead, now: noon.addingTimeInterval(Double(seconds)))) == nil)
        }

        let building = [TrelloList(name: ListKind.building.rawValue, cards: [task])]
        let afterMoveUpdate = refresh.refresh(inputs(building), now: noon.addingTimeInterval(70))
        let afterMove = try #require(afterMoveUpdate)
        #expect(afterMove.snapshot.tasks(in: .ready).isEmpty)
        #expect(afterMove.snapshot.tasks(in: .building).map(\.id) == [task.id])
        #expect(afterMove.snapshot.tasks.first?.status == taskStatus(nil, in: .building))

        let data = DispatcherData(cards: [task.id: CardState(shortLink: task.shortLink, phase: .building)])
        let afterDispatcherUpdate = refresh.refresh(inputs(building, dispatcher: data), now: noon.addingTimeInterval(80))
        let afterDispatcher = try #require(afterDispatcherUpdate)
        #expect(afterDispatcher.snapshot.tasks.first?.status == taskStatus(.building, in: .building))
    }

    @Test func clockChangesSilenceAndDoneWithoutAnotherRead() throws {
        var refresh = BoardRefresh()
        let live = card("live")
        let finished = card("finished", active: noon.addingTimeInterval(-7 * 86_400))
        let lists = [TrelloList(name: "Building", cards: [live]), TrelloList(name: "Done", cards: [finished])]
        let data = DispatcherData(cards: [live.id: CardState(shortLink: live.shortLink, phase: .building, builder: "fixture")])
        let activity = T3Activity([T3Thread(id: "fixture", updatedAt: ago(30), active: true)])
        let read = inputs(lists, dispatcher: data, activity: activity)
        let firstUpdate = refresh.refresh(read, now: noon)
        let first = try #require(firstUpdate)
        #expect(first.snapshot.running().map(\.id) == [live.id])
        #expect(first.snapshot.tasks(in: .done).map(\.id) == [finished.id])
        #expect((refresh.refresh(read, now: noon)) == nil)

        let laterUpdate = refresh.refresh(read, now: noon.addingTimeInterval(10))
        let later = try #require(laterUpdate)
        #expect(later.snapshot.running().isEmpty)
        #expect(later.snapshot.stuck().map(\.id) == [live.id])
        #expect(later.snapshot.tasks(in: .done).isEmpty)
        #expect((refresh.refresh(read, now: noon.addingTimeInterval(59))) == nil)

        let anotherMinuteUpdate = refresh.refresh(read, now: noon.addingTimeInterval(60))
        let anotherMinute = try #require(anotherMinuteUpdate)
        #expect(anotherMinute.snapshot.tasks.first?.stuck != later.snapshot.tasks.first?.stuck)
        let rolledBackUpdate = refresh.refresh(read, now: noon)
        let rolledBack = try #require(rolledBackUpdate)
        #expect(rolledBack.snapshot == first.snapshot)
    }

    @Test func metricsExpireWithTheClock() throws {
        var refresh = BoardRefresh()
        let completed = noon.addingTimeInterval(-30 * 86_400)
        let task = card("finished")
        let data = DispatcherData(cards: [
            task.id: CardState(shortLink: task.shortLink, repo: "example/project", phase: .done,
                               doneAt: noon.addingTimeInterval(-14 * 86_400))
        ], events: [
            PhaseEvent(at: completed.addingTimeInterval(-60), card: task.shortLink, to: .building),
            PhaseEvent(at: completed, card: task.shortLink, to: .done)
        ])
        let read = inputs([TrelloList(name: "Done", cards: [task])], dispatcher: data)
        let firstUpdate = refresh.refresh(read, now: noon)
        let first = try #require(firstUpdate)
        #expect(first.cycles[""]?.tasks == 1)
        #expect(first.reviewLoad.first?.tasks == 1)
        let expiredUpdate = refresh.refresh(read, now: noon.addingTimeInterval(10))
        let expired = try #require(expiredUpdate)
        #expect(expired.snapshot == first.snapshot)
        #expect(expired.cycles.isEmpty)
        #expect(expired.reviewLoad.isEmpty)
    }

    @Test func commentIdentityAndUnreadQuestionsInvalidateTheBoard() throws {
        var refresh = BoardRefresh()
        let task = card("question")
        var read = inputs([TrelloList(name: "Needs you", cards: [task])])
        read.comments[task.id] = [TrelloComment(at: noon, text: "Dispatcher | Sergio ask: Fixture question", id: "first")]
        let firstUpdate = refresh.refresh(read, now: noon)
        let first = try #require(firstUpdate)
        read.comments[task.id]?[0].id = "second"
        let changedUpdate = refresh.refresh(read, now: noon.addingTimeInterval(10))
        let changed = try #require(changedUpdate)
        #expect(first.snapshot != changed.snapshot)
        #expect(changed.snapshot.decisions.first?.ask?.id == "second")
        read.unread.insert(task.id)
        let unreadUpdate = refresh.refresh(read, now: noon.addingTimeInterval(20))
        let unread = try #require(unreadUpdate)
        #expect(unread.snapshot.decisions.first?.ask == nil)
    }

    @Test func equivalentReadsErrorsAndRecovery() throws {
        let source = BoardSource<[TrelloList]>()
        let lists = [TrelloList(name: "Ready", cards: [card("fixture")])]
        source.state = Source(value: lists, lastGood: noon)
        var refresh = BoardRefresh()
        #expect((refresh.refresh(inputs(lists), now: noon)) != nil)
        let changes = Mutex(0)
        func observeSource() {
            withObservationTracking { _ = source.state } onChange: { changes.withLock { $0 += 1 } }
        }

        observeSource()
        let checked = noon.addingTimeInterval(60)
        source.state = Source(value: lists, lastGood: checked)
        #expect(changes.withLock { $0 } == 0)
        #expect(source.state.lastGood == checked)
        var schedule = PollSchedule()
        #expect((schedule.next(visible: true, lastStatus: 429)) == 120)
        source.state = refreshed(source.state, at: checked) { throw BadDate(text: "fixture") }
        #expect(source.state.problem != nil)
        #expect(source.state.value == lists)
        #expect(changes.withLock { $0 } == 1)
        let duringError = try #require(source.state.value)
        #expect((refresh.refresh(inputs(duringError), now: checked)) == nil)

        observeSource()
        #expect((schedule.next(visible: true, lastStatus: 200)) == 60)
        let recovered = checked.addingTimeInterval(120)
        source.state = Source(value: lists, lastGood: recovered)
        #expect(source.state.problem == nil)
        #expect(source.state.lastGood == recovered)
        #expect(changes.withLock { $0 } == 2)
        #expect((refresh.refresh(inputs(lists), now: recovered)) == nil)
    }

    @Test func deliverableCardsUpdateWhenTheirInputsChange() {
        var refresh = BoardFeatureRefresh()
        let task = card("fixture", desc: "Topic: Original")
        let lists = [TrelloList(name: "Ready", cards: [task])]
        var data = DispatcherData()
        let initial = refresh.refresh(lists: lists, dispatcher: data, repos: nil, features: [:])
        #expect(initial?.first?.feature == "Original")
        #expect(initial?.first?.seen.stage == .moving)

        data.events = history(task.shortLink, [(10, .building)])
        let unchanged = refresh.refresh(lists: lists, dispatcher: data, repos: nil, features: [:])
        #expect(unchanged == nil)

        data.cards[task.id] = CardState(shortLink: task.shortLink, phase: .stopped)
        let changed = refresh.refresh(lists: lists, dispatcher: data, repos: nil, features: [task.id: "Renamed"])
        #expect(changed?.first?.feature == "Renamed")
        #expect(changed?.first?.seen.stage == .resting)
    }

    @Test func replacingSourceReleasesEarlierGenerations() {
        final class Reading: Equatable {
            let number: Int
            init(_ number: Int) { self.number = number }
            static func == (lhs: Reading, rhs: Reading) -> Bool { lhs.number == rhs.number }
        }

        let source = BoardSource<Reading>()
        for number in 0..<100 {
            weak var previous = source.state.value
            let next = Reading(number)
            source.state = Source(value: next, lastGood: noon)
            #expect(previous == nil)
            previous = next
            #expect(source.state.value === next)
            source.state = Source(value: Reading(number), lastGood: noon.addingTimeInterval(60))
            #expect(source.state.value === previous)
        }
    }
}
