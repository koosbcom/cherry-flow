import Foundation

// CF-640: pure rules the Operator screen and the 18:00 summary read from `runs.jsonl` (contract in
// kits/native-agents/README.md). Only the dispatcher writes that file, always by appending, so the app never prunes
// it: these functions only filter what is shown. A rewrite by the app could drop a line appended at the same moment.

/// How many days the Operator's share looks back.
public let operatorShareDays = 14
/// How many days of runs the Operator screen shows.
public let operatorHistoryDays = 90
/// The local hour of the daily summary.
public let operatorDigestHour = 18

private let day: TimeInterval = 24 * 60 * 60

/// The Operator's share of the questions it took in the last 14 days.
public struct OperatorShare: Equatable, Sendable {
    /// Runs with outcome `answered`.
    public var answered: Int
    /// Every run that reached the Operator, whatever its outcome: answered, escalated, timed out or failed.
    public var received: Int
    /// `answered / received` as 0...100, nil when nothing was received (no runs is not 0 %).
    public var percent: Double? {
        received == 0 ? nil : Double(answered) / Double(received) * 100
    }

    public init(answered: Int, received: Int) {
        self.answered = answered
        self.received = received
    }
}

/// One run per `id`. When the dispatcher appends a later line for a run already in the file, that line supersedes the
/// earlier ones, so a run is never counted twice. Order of first appearance is kept.
public func operatorLatestRuns(_ runs: [OperatorRun]) -> [OperatorRun] {
    var index: [String: Int] = [:]
    var out: [OperatorRun] = []
    for run in runs {
        if let at = index[run.id] {
            out[at] = run
        } else {
            index[run.id] = out.count
            out.append(run)
        }
    }
    return out
}

/// The share of the last 14 days: runs with `now - 14 days <= at <= now`. The denominator is every question the
/// Operator took, the ones it brought to the owner included; superseded lines are left out.
public func operatorShare(_ runs: [OperatorRun], now: Date) -> OperatorShare {
    let from = now.addingTimeInterval(-Double(operatorShareDays) * day)
    let window = operatorLatestRuns(runs).filter { $0.at >= from && $0.at <= now }
    return OperatorShare(answered: window.filter { $0.outcome == .answered }.count, received: window.count)
}

/// The runs the screen shows: `at >= now - 90 days`, newest first. Superseded lines are left out.
public func operatorHistory(_ runs: [OperatorRun], now: Date) -> [OperatorRun] {
    let from = now.addingTimeInterval(-Double(operatorHistoryDays) * day)
    return operatorLatestRuns(runs).filter { $0.at >= from }.sorted { $0.at > $1.at }
}

/// The most recent local 18:00 at or before `now`: today's once it has struck, else yesterday's.
public func operatorDigestMark(now: Date, calendar: Calendar) -> Date? {
    guard let today = calendar.date(bySettingHour: operatorDigestHour, minute: 0, second: 0, of: now) else { return nil }
    if today <= now { return today }
    guard let yesterday = calendar.date(byAdding: .day, value: -1, to: calendar.startOfDay(for: now)) else { return nil }
    return calendar.date(bySettingHour: operatorDigestHour, minute: 0, second: 0, of: yesterday)
}

/// The 18:00 mark a summary is due for, or nil. The mark is the most recent local 18:00 that has passed (the
/// calendar's time zone, the Mac's for the app); it is due only when later than `lastSent`, so a Mac asleep or an
/// app closed at 18:00 still gets it on the next check, and each mark gives at most one summary. Store the returned
/// mark as the new `lastSent`.
public func operatorDigestDue(lastSent: Date?, now: Date, calendar: Calendar) -> Date? {
    guard let mark = operatorDigestMark(now: now, calendar: calendar) else { return nil }
    if let lastSent, mark <= lastSent { return nil }
    return mark
}

/// What the daily summary says.
public struct OperatorDigest: Equatable, Sendable {
    public var answered: Int
    public var escalated: Int
    /// Runs with outcome `timedOut`.
    public var timedOut: Int
    public var failed: Int

    public init(answered: Int, escalated: Int, timedOut: Int, failed: Int = 0) {
        self.answered = answered
        self.escalated = escalated
        self.timedOut = timedOut
        self.failed = failed
    }

    /// The notification's title.
    public var title: String { coreText("Operator today", table: "Operator") }

    /// The notification's body.
    public var body: String {
        let counts = coreText("%lld answered, %lld brought to you, %lld timed out.", table: "Operator",
                              answered, escalated, timedOut)
        guard failed > 0 else { return counts }
        return counts + " " + coreText("%lld failed.", table: "Operator", failed)
    }
}

/// The summary of the runs with `since < at <= now`, or nil when there are none (no notification then). Pass the
/// previous mark as `since` and the due mark as `now`, so a run is in exactly one summary.
public func operatorDigest(_ runs: [OperatorRun], since: Date, now: Date) -> OperatorDigest? {
    let window = operatorLatestRuns(runs).filter { $0.at > since && $0.at <= now }
    guard !window.isEmpty else { return nil }
    func count(_ outcome: OperatorOutcome) -> Int { window.filter { $0.outcome == outcome }.count }
    return OperatorDigest(answered: count(.answered), escalated: count(.escalated), timedOut: count(.timedOut),
                          failed: count(.failed))
}
