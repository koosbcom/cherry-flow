import Foundation

// Step 9, part 4: reminders about what keeps waiting for Sergio (decisions, stage approvals). The first comes once an item has
// waited `firstAfterHours`, so it never repeats the notification that announced it; then one every `repeatHours`. Both are scaled by
// the project's factor. Nothing in quiet hours, read on the local clock so a daylight-saving day does not shift them.

/// A project's urgency multiplier, kept to 0.25…4. Nil or not a number: 1.
public func nudgeFactor(_ factor: Double?) -> Double {
    guard let f = factor, f.isFinite else { return 1 }
    return min(max(f, 0.25), 4)
}

/// Inside quiet hours. Start after end crosses midnight; start equal to end means none.
public func isQuietTime(_ now: Date, settings: NudgeSettings, calendar: Calendar = .current) -> Bool {
    let start = settings.quietStart, end = settings.quietEnd
    guard start != end else { return false }
    let c = calendar.dateComponents([.hour, .minute], from: now)
    let minute = (c.hour ?? 0) * 60 + (c.minute ?? 0)
    return start < end ? (minute >= start && minute < end) : (minute >= start || minute < end)
}

/// The items to nudge now, given the settings, each project's factor, quiet hours and the book.
public func nudgesDue(_ items: [WaitingItem], settings: NudgeSettings, factors: [String: Double], book: NudgeBook, now: Date, calendar: Calendar = .current) -> [WaitingItem] {
    guard settings.on, !isQuietTime(now, settings: settings, calendar: calendar) else { return [] }
    return items.filter { item in
        let factor = nudgeFactor(factors[item.project]), hour: TimeInterval = 3600
        if let last = book.last[item.id] { return now.timeIntervalSince(last) >= max(settings.repeatHours, 0) * factor * hour }
        return now.timeIntervalSince(item.since) >= max(settings.firstAfterHours, 0) * factor * hour
    }
}

extension NudgeBook {
    /// Only the items still waiting: one that stopped and comes back later starts over.
    public func pruned(keeping items: [WaitingItem], holding: [String] = [], now: Date? = nil) -> NudgeBook {
        let ids = Set(items.map(\.id))
        var b = self
        b.last = last.filter { ids.contains($0.key) }
        return b
    }

    public mutating func record(_ items: [WaitingItem], at now: Date) {
        for item in items { last[item.id] = now }
    }
}

/// "Waiting 6 h: Save the cart". Minutes under an hour, days from two days on.
public func nudgeTitle(_ item: WaitingItem, now: Date) -> String {
    let minutes = max(0, Int(now.timeIntervalSince(item.since) / 60))
    let span = minutes < 60 ? "\(minutes) min" : minutes < 48 * 60 ? "\(minutes / 60) h" : "\(minutes / (24 * 60)) days"
    return "Waiting \(span): \(item.title)"
}

public func waitingDecision(_ d: Decision) -> WaitingItem? { nil }
public func decisionNudgePrefix(card: String) -> String { "" }
