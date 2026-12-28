import Foundation

// CF-646: the daily 18:00 Operator summary. Nothing is scheduled with macOS; the app's own tick decides, so a Mac asleep
// or an app closed at 18:00 still gets it on the next tick. `operator/digest.json` remembers the last mark sent, and is
// written before the notification is asked for, so a restart in between never sends the same mark twice.

/// The file that remembers the last summary sent.
public func operatorDigestStateURL(home: URL) -> URL {
    home.appendingPathComponent("Library/Application Support/Cherry Flow/operator/digest.json")
}

/// What `digest.json` holds: the 18:00 mark of the last summary sent.
public struct OperatorDigestState: Codable, Equatable, Sendable {
    public var lastSent: Date?

    public init(lastSent: Date? = nil) { self.lastSent = lastSent }

    /// A missing, unreadable or broken file counts as never sent.
    public static func load(url: URL) -> OperatorDigestState {
        guard let data = try? Data(contentsOf: url),
              let state = try? decoder.decode(OperatorDigestState.self, from: data) else { return OperatorDigestState() }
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

/// The notification id of one mark: the mark's local date, so the same mark always gives the same id and macOS
/// replaces rather than stacks a repeat.
public func operatorDigestNotificationID(mark: Date, calendar: Calendar) -> String {
    let d = calendar.dateComponents([.year, .month, .day], from: mark)
    return String(format: "operator-digest-%04d-%02d-%02d", d.year ?? 0, d.month ?? 0, d.day ?? 0)
}

/// A summary to show now.
public struct OperatorDigestSend: Equatable, Sendable {
    public var id: String
    public var mark: Date
    public var digest: OperatorDigest
}

/// One tick of the daily summary. Returns what to show, or nil. A summary goes out only when the mark is due, a
/// project has the Operator rule on, and there were runs between the previous mark and this one (decided 2026-12-27).
/// The mark is saved before returning; when the save fails nothing is shown, so the next tick tries again rather than
/// risk a second copy after a restart.
public func operatorDigestTick(runs: [OperatorRun], ruleOn: Bool, stateURL: URL, now: Date,
                               calendar: Calendar) throws -> OperatorDigestSend? {
    guard ruleOn else { return nil }
    let state = OperatorDigestState.load(url: stateURL)
    guard let mark = operatorDigestDue(lastSent: state.lastSent, now: now, calendar: calendar),
          let since = operatorDigestMark(now: mark.addingTimeInterval(-1), calendar: calendar),
          let digest = operatorDigest(runs, since: since, now: mark) else { return nil }
    try OperatorDigestState(lastSent: mark).save(url: stateURL)
    return OperatorDigestSend(id: operatorDigestNotificationID(mark: mark, calendar: calendar), mark: mark, digest: digest)
}
