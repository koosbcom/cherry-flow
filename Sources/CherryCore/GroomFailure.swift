import Foundation

/// The dispatcher waits this long before it starts a failed groomer again.
let groomRetryInterval: TimeInterval = 3600

/// When the groomer last failed to start, by card id. A groomer that is deciding again has no failure.
public func loadGroomFailures(_ data: Data) throws -> [String: Date] {
    struct File: Decodable { struct G: Decodable { var phase: String?; var failedAt: Double? }; var groom: [String: G]? }
    return (try JSONDecoder().decode(File.self, from: data).groom ?? [:]).compactMapValues { g in
        guard g.phase != "deciding", let at = g.failedAt else { return nil }
        return Date(timeIntervalSince1970: at / 1000)
    }
}

/// The latest `groom:` error of each card in the event log, by the card named on the line. Half-written lines are skipped.
public func loadGroomReasons(_ data: Data) -> [String: String] {
    struct Line: Decodable { var card, error: String? }
    let decoder = JSONDecoder(), marker = Data(#""groom: "#.utf8), prefix = "groom: "
    var reasons: [String: String] = [:]
    for line in data.split(separator: UInt8(ascii: "\n")) where line.range(of: marker) != nil {
        guard let e = try? decoder.decode(Line.self, from: line), let card = e.card, let text = e.error, text.hasPrefix(prefix) else { continue }
        // The latest line wins: one without a reason clears an older one, and a reason is kept exactly as written.
        let reason = String(text.dropFirst(prefix.count))
        reasons[card] = reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : reason
    }
    return reasons
}

extension DispatcherData {
    /// Reads what the Board needs from events.jsonl. A missing log means no events, not an unreadable folder.
    public mutating func readEvents(_ log: Data?) {
        let log = log ?? Data()
        events = loadEvents(log)
        groomReasons = loadGroomReasons(log)
    }

    /// A To Do card whose groomer failed less than an hour ago: when it tries again, and why it failed if the log says.
    func activeGroomFailure(for card: TrelloCard, in list: ListKind, clock: inout BoardRefreshClock) -> (retryAt: Date, reason: String?)? {
        // The groom entry alone decides: a leftover entry in `cards` does not hide a recent failure.
        guard list == .toDo, let failed = groomFailures[card.id] else { return nil }
        let retryAt = failed.addingTimeInterval(groomRetryInterval)
        guard clock.now < retryAt else { return nil }
        clock.changes(at: retryAt)
        return (retryAt, groomReasons[card.shortLink] ?? groomReasons[card.id])
    }
}

/// What the Board says about a card whose preparation failed.
func groomFailedText(retryAt: Date) -> String {
    coreText("Preparation failed. Retrying at %@.", table: "Shell", retryAt.formatted(date: .omitted, time: .shortened))
}

/// Runs after `withWaits`, which is left as it is. On a card whose preparation failed, the dependency warning moves to its own
/// field, a card it waits for is still named (next to that warning or a leftover dispatcher phase), and the failure becomes the stuck reason the Overview counts.
func withGroomFailures(_ tasks: [TaskItem]) -> [TaskItem] {
    let waits = CardWaits(tasks)
    return tasks.map { t in
        guard let failure = t.groomFailure else { return t }
        var t = t
        t.dependencyWarning = t.stuck
        // `withWaits` names the wait only on a card with no phase and no warning; a failed card names it in every case.
        if t.status == failure, let wait = waits.wait(for: t), wait.parked == nil, let first = wait.on.first {
            t.status = coreText("Waiting for %@", table: "Shell", first.reference)
        }
        t.stuck = failure
        return t
    }
}
