import Foundation
import Testing
@testable import CherryCore

@Suite struct BacklogSummaryTests {
    private static var utc: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(secondsFromGMT: 0)!
        return c
    }

    private func makeTask(
        _ id: String,
        project: String = "Storefront",
        list: ListKind,
        running: Bool = false,
        since: Date? = noon,
        cardActivity: Date? = nil,
        doneAt: Date? = nil
    ) -> TaskItem {
        TaskItem(
            id: "id-\(id)",
            shortLink: id,
            url: URL(string: "https://example.com/\(id)")!,
            project: project,
            title: "Task \(id)",
            topic: nil,
            list: list,
            phase: nil,
            status: "",
            running: running,
            stuck: nil,
            since: since,
            lastActivity: nil,
            repo: nil,
            pr: nil,
            cardActivity: cardActivity,
            doneAt: doneAt
        )
    }

    @Test("CF-495 empty snapshot produces zero counts and zero fractions")
    func emptySnapshot() {
        let summary = BacklogSummary(snapshot: BoardSnapshot(), project: nil, now: noon, calendar: Self.utc)
        #expect(summary.lists.map(\.kind) == ListKind.columns)
        #expect(summary.lists.allSatisfy { $0.count == 0 && $0.fraction == 0 })
        #expect(summary.totalOnBoard == 0)
        #expect(summary.runningCount == 0)
        #expect(summary.needsYouCount == 0)
        #expect(summary.dailyDone.count == 7)
        #expect(summary.dailyDone.allSatisfy { $0.count == 0 && $0.fraction == 0 })
        #expect(summary.doneRecentTotal == 0)
    }

    @Test("CF-495 counts board columns, filters by project, and ignores backlog and discarded")
    func countsByListAndProject() {
        var snapshot = BoardSnapshot()
        snapshot.tasks = [
            makeTask("1", project: "Storefront", list: .toDo),
            makeTask("2", project: "Storefront", list: .toDo),
            makeTask("3", project: "Storefront", list: .building, running: true),
            makeTask("4", project: "Storefront", list: .needsYou),
            makeTask("5", project: "Storefront", list: .done, since: noon),
            makeTask("6", project: "Storefront", list: .discarded),
            makeTask("7", project: "Billing", list: .ready),
            makeTask("8", project: "Billing", list: .building, running: true),
            makeTask("9", project: "Billing", list: .backlog),
        ]

        let all = BacklogSummary(snapshot: snapshot, project: nil, now: noon, calendar: Self.utc)
        #expect(all.totalOnBoard == 7)
        #expect(all.runningCount == 2)
        #expect(all.needsYouCount == 1)
        #expect(all.lists.first { $0.kind == .toDo }?.count == 2)
        #expect(all.lists.first { $0.kind == .toDo }?.fraction == 1.0)
        #expect(all.lists.first { $0.kind == .building }?.count == 2)
        #expect(all.lists.first { $0.kind == .ready }?.count == 1)
        #expect(all.lists.first { $0.kind == .ready }?.fraction == 0.5)

        let storefront = BacklogSummary(snapshot: snapshot, project: "Storefront", now: noon, calendar: Self.utc)
        #expect(storefront.totalOnBoard == 5)
        #expect(storefront.runningCount == 1)
        #expect(storefront.needsYouCount == 1)
        #expect(storefront.lists.first { $0.kind == .ready }?.count == 0)
        #expect(storefront.lists.first { $0.kind == .toDo }?.count == 2)
        #expect(storefront.lists.first { $0.kind == .toDo }?.fraction == 1.0)
        #expect(storefront.lists.first { $0.kind == .building }?.fraction == 0.5)
    }

    @Test("CF-495 buckets completed cards across the last 7 days with cardActivity fallback")
    func dailyDoneBucketing() {
        var snapshot = BoardSnapshot()
        let twoDaysAgo = ago(2 * 24 * 60)
        let sixDaysAgo = ago(6 * 24 * 60)
        let eightDaysAgo = ago(8 * 24 * 60)
        snapshot.tasks = [
            makeTask("d1", list: .done, since: noon),
            makeTask("d2", list: .done, since: ago(60)),
            makeTask("d3", list: .done, since: nil, cardActivity: twoDaysAgo),
            makeTask("d4", list: .done, since: sixDaysAgo),
            makeTask("d5", list: .done, since: eightDaysAgo),
            makeTask("d6", list: .done, since: nil, cardActivity: nil),
            makeTask("open", list: .building, since: noon),
        ]

        let summary = BacklogSummary(snapshot: snapshot, project: "Storefront", now: noon, calendar: Self.utc)
        #expect(summary.dailyDone.count == 7)
        #expect(summary.doneRecentTotal == 4)
        #expect(summary.dailyDone[0].count == 1) // 6 days ago
        #expect(summary.dailyDone[0].fraction == 0.5)
        #expect(summary.dailyDone[4].count == 1) // 2 days ago (cardActivity fallback)
        #expect(summary.dailyDone[6].count == 2) // today
        #expect(summary.dailyDone[6].fraction == 1.0)
        #expect(summary.dailyDone.first!.date < summary.dailyDone.last!.date)
    }

    @Test("CF-495 uses doneAt rather than phaseAt when they differ")
    func usesDoneAtOverPhaseAt() {
        let twoDaysAgo = ago(2 * 24 * 60)
        let doneCard = card("c1", "[Storefront] Shipped feature", active: noon)
        let state = CardState(
            shortLink: doneCard.shortLink,
            phase: .done,
            phaseAt: noon,
            doneAt: twoDaysAgo
        )
        let snapshot = buildSnapshot(
            boardLists: [CardList(name: "Done", cards: [doneCard])],
            dispatcher: DispatcherData(cards: [doneCard.id: state]),
            t3: nil,
            now: noon
        )

        let summary = BacklogSummary(snapshot: snapshot, project: "Storefront", now: noon, calendar: Self.utc)
        #expect(summary.doneRecentTotal == 1)
        #expect(summary.dailyDone[4].count == 1) // 2 days ago (doneAt)
        #expect(summary.dailyDone[6].count == 0) // not today (phaseAt)
    }

    @Test("CF-495 card finished 6 days and 18 hours ago matches both 7-day indicators")
    func sixDaysEighteenHoursAgreesAcrossIndicators() {
        let sixDaysEighteenHoursAgo = ago((6 * 24 + 18) * 60)
        let doneCard = card("c2", "[Storefront] Older done card", active: sixDaysEighteenHoursAgo)
        let state = CardState(
            shortLink: doneCard.shortLink,
            phase: .done,
            phaseAt: sixDaysEighteenHoursAgo,
            doneAt: sixDaysEighteenHoursAgo
        )
        let snapshot = buildSnapshot(
            boardLists: [CardList(name: "Done", cards: [doneCard])],
            dispatcher: DispatcherData(cards: [doneCard.id: state]),
            t3: nil,
            now: noon
        )

        let summary = BacklogSummary(snapshot: snapshot, project: "Storefront", now: noon, calendar: Self.utc)
        let boardDone = summary.lists.first { $0.kind == .done }?.count ?? 0
        #expect(boardDone == 1)
        #expect(summary.doneRecentTotal == 1)
        #expect(summary.dailyDone[0].count == 1)
    }
}
