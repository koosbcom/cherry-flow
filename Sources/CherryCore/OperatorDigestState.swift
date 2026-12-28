import Foundation

// CF-646: the daily 18:00 Operator summary. Nothing is scheduled with macOS; the app's own tick decides, so a Mac asleep
// or an app closed at 18:00 still gets it on the next tick. `operator/digest.json` remembers the last mark sent, and is
// written before the notification is asked for, so a restart in between never sends the same mark twice.

/// The file that remembers the last summary sent.
public func operatorDigestStateURL(home: URL) -> URL {
    home.appendingPathComponent("Library/Application Support/Cherry Flow/operator/digest.json")
}

/// What `digest.json` holds: the 18:00 mark of the last summary sent, and its local date (`2026-12-28`). The date is
/// what stops a second summary on the same day after the Mac's time zone changes, when the next 18:00 is a later instant.
public struct OperatorDigestState: Codable, Equatable, Sendable {
    public var lastSent: Date?
    /// Always written with `lastSent`; a file with one and not the other counts as never sent.
    public var lastDate: String?

    public init(lastSent: Date? = nil, lastDate: String? = nil) {
        self.lastSent = lastSent
        self.lastDate = lastDate
    }

    /// A missing, unreadable or broken file counts as never sent. Broken includes a file missing `lastSent` or
    /// `lastDate`, a `lastDate` that is not a real `yyyy-MM-dd`, and a pair that cannot be one 18:00 mark: `lastDate` at
    /// 18:00 read as UTC, minus `lastSent`, must be within -12 and +14 hours (the span of the world's time zones).
    public static func load(url: URL) -> OperatorDigestState {
        guard let data = try? Data(contentsOf: url),
              let state = try? decoder.decode(OperatorDigestState.self, from: data),
              let sent = state.lastSent, let day = state.lastDate,
              let utcMark = operatorDigestDayStart(day)?.addingTimeInterval(Double(operatorDigestHour) * 3600) else {
            return OperatorDigestState()
        }
        let offset = utcMark.timeIntervalSince(sent)
        guard offset >= -12 * 3600, offset <= 14 * 3600 else { return OperatorDigestState() }
        return state
    }

    /// Writes the whole file at once, so a crash leaves the old file or the new one, never half of it.
    public func save(url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Self.encoder.encode(self).write(to: url, options: .atomic)
    }

    private static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.sortedKeys]
        return e
    }()
}

/// The mark's local date, `2026-12-28`: Gregorian in the calendar's time zone, whatever calendar the Mac shows, so a
/// switch of calendar never changes the stored day. Zero-padded, so two dates compare as strings.
public func operatorDigestDay(mark: Date, calendar: Calendar) -> String {
    var gregorian = Calendar(identifier: .gregorian)
    gregorian.timeZone = calendar.timeZone
    let d = gregorian.dateComponents([.year, .month, .day], from: mark)
    return String(format: "%04d-%02d-%02d", d.year ?? 0, d.month ?? 0, d.day ?? 0)
}

/// Midnight UTC of `day`, or nil when it is not a real Gregorian date written as `yyyy-MM-dd`.
func operatorDigestDayStart(_ day: String) -> Date? {
    guard day.wholeMatch(of: /\d{4}-\d{2}-\d{2}/) != nil else { return nil }
    let parts = day.split(separator: "-").compactMap { Int($0) }
    var utc = Calendar(identifier: .gregorian)
    utc.timeZone = TimeZone(identifier: "UTC")!
    guard parts.count == 3, let date = utc.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2])),
          operatorDigestDay(mark: date, calendar: utc) == day else { return nil }
    return date
}

/// The notification id of one mark: the mark's local date, so the same mark always gives the same id and macOS
/// replaces rather than stacks a repeat.
public func operatorDigestNotificationID(mark: Date, calendar: Calendar) -> String {
    "operator-digest-" + operatorDigestDay(mark: mark, calendar: calendar)
}

/// A summary to show now.
public struct OperatorDigestSend: Equatable, Sendable {
    public var id: String
    public var mark: Date
    public var digest: OperatorDigest
}

/// One tick of the daily summary. Returns what to show, or nil. A summary goes out only when the mark is due, a
/// project has the Operator rule on, and there were runs since the last mark sent (decided 2026-12-27). After days with
/// the app closed, the summary covers every run since that mark; with no mark saved, the day before this mark. A mark
/// whose local date is not after the last date sent gives nothing, so a time zone change never repeats a day.
/// The mark is saved before returning; when the save fails nothing is shown, so the next tick tries again rather than
/// risk a second copy after a restart.
public func operatorDigestTick(runs: [OperatorRun], ruleOn: Bool, stateURL: URL, now: Date,
                               calendar: Calendar) throws -> OperatorDigestSend? {
    guard ruleOn else { return nil }
    let state = OperatorDigestState.load(url: stateURL)
    guard let mark = operatorDigestDue(lastSent: state.lastSent, now: now, calendar: calendar) else { return nil }
    let day = operatorDigestDay(mark: mark, calendar: calendar)
    if let last = state.lastDate, day <= last { return nil }
    guard let since = state.lastSent ?? operatorDigestMark(now: mark.addingTimeInterval(-1), calendar: calendar),
          let digest = operatorDigest(runs, since: since, now: mark) else { return nil }
    try OperatorDigestState(lastSent: mark, lastDate: day).save(url: stateURL)
    return OperatorDigestSend(id: operatorDigestNotificationID(mark: mark, calendar: calendar), mark: mark, digest: digest)
}
