import Foundation

/// CF-495: board distribution and recent completions shown when the Backlog screen is empty.
public struct BacklogSummary: Equatable, Sendable {
    public struct ListCount: Equatable, Sendable {
        public var kind: ListKind
        public var count: Int
        /// Share of the largest column count, in 0...1 (0 when every column is empty).
        public var fraction: Double

        public init(kind: ListKind, count: Int, fraction: Double) {
            self.kind = kind
            self.count = count
            self.fraction = fraction
        }
    }

    public struct DayCount: Equatable, Sendable {
        public var date: Date
        public var count: Int
        /// Share of the busiest day in the window, in 0...1 (0 when nothing finished).
        public var fraction: Double

        public init(date: Date, count: Int, fraction: Double) {
            self.date = date
            self.count = count
            self.fraction = fraction
        }
    }

    public var lists: [ListCount]
    public var dailyDone: [DayCount]
    public var totalOnBoard: Int
    public var runningCount: Int
    public var needsYouCount: Int
    public var doneRecentTotal: Int

    public init(snapshot: BoardSnapshot, project: String?, now: Date, days: Int = 7, calendar: Calendar = .current) {
        let counts = ListKind.columns.map { ($0, snapshot.tasks(in: $0, project: project).count) }
        let maxList = counts.map(\.1).max() ?? 0
        lists = counts.map { kind, count in
            ListCount(kind: kind, count: count, fraction: maxList > 0 ? Double(count) / Double(maxList) : 0)
        }
        totalOnBoard = counts.map(\.1).reduce(0, +)
        runningCount = snapshot.running(project: project).count
        needsYouCount = snapshot.tasks(in: .needsYou, project: project).count

        let windowDays = max(1, days)
        let today = calendar.startOfDay(for: now)
        let bucketDates = (0..<windowDays).compactMap { offset in
            calendar.date(byAdding: .day, value: -(windowDays - 1 - offset), to: today)
        }
        var perDay = Array(repeating: 0, count: bucketDates.count)
        for task in snapshot.tasks(in: .done, project: project) {
            guard let completed = task.since ?? task.cardActivity else { continue }
            if let index = bucketDates.firstIndex(where: { calendar.isDate(completed, inSameDayAs: $0) }) {
                perDay[index] += 1
            }
        }
        let maxDay = perDay.max() ?? 0
        dailyDone = zip(bucketDates, perDay).map { date, count in
            DayCount(date: date, count: count, fraction: maxDay > 0 ? Double(count) / Double(maxDay) : 0)
        }
        doneRecentTotal = perDay.reduce(0, +)
    }
}
