import Foundation

// Step 9, part 4: reminders about what keeps waiting for Sergio (decisions, stage approvals). The first comes once an item has
// waited `firstAfterHours`, so it never repeats the notification that announced it; then one every `repeatHours`. Both are scaled by
// the project's factor. Nothing in quiet hours, read on the local clock so a daylight-saving day does not shift them.

/// A project's urgency multiplier, kept to 0.25…4. Nil or not a number: 1.
public func nudgeFactor(_ factor: Double?) -> Double {
    guard let f = factor, !f.isNaN else { return 1 }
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

/// The items to nudge now, given the settings, each project's factor, quiet hours and the book. Whatever the settings, the first
/// comes no sooner than half an hour and the next no sooner than an hour; a setting that is not a number counts as its default.
public func nudgesDue(_ items: [WaitingItem], settings: NudgeSettings, factors: [String: Double], book: NudgeBook, now: Date, calendar: Calendar = .current) -> [WaitingItem] {
    guard settings.on, !isQuietTime(now, settings: settings, calendar: calendar) else { return [] }
    let defaults = NudgeSettings(), hour: TimeInterval = 3600
    let first = settings.firstAfterHours.isFinite ? settings.firstAfterHours : defaults.firstAfterHours
    let again = settings.repeatHours.isFinite ? settings.repeatHours : defaults.repeatHours
    return items.filter { item in
        let factor = nudgeFactor(factors[item.project])
        // A time recorded while the clock was ahead counts as now.
        if let last = book.last[item.id] { return now.timeIntervalSince(min(last, now)) >= max(again * factor, 1) * hour }
        return now.timeIntervalSince(item.since) >= max(first * factor, 0.5) * hour
    }
}

/// The start of the ids of one card's decisions, `decision-<card>@<asked>`.
public func decisionNudgePrefix(card: String) -> String { "decision-\(card)@" }

/// A decision as something waiting, known by its card and its ask's own time. Nil while its question can't be read (`ask` is nil):
/// its waiting time is then only a guess, and an id made from that guess would look like a new question.
public func waitingDecision(_ d: Decision) -> WaitingItem? {
    guard let card = d.card, let ask = d.ask else { return nil }
    return WaitingItem(id: decisionNudgePrefix(card: card.id) + "\(Int(ask.at.timeIntervalSince1970))", project: card.project, title: card.title, since: ask.at)
}

extension NudgeBook {
    /// Only the items still waiting, and those whose id starts with one of `holding` (a question that can't be read right now):
    /// one that stopped and comes back later starts over. With `now`, a time later than now becomes now.
    public func pruned(keeping items: [WaitingItem], holding: [String] = [], now: Date? = nil) -> NudgeBook {
        let ids = Set(items.map(\.id))
        var b = self
        b.last = last.filter { e in ids.contains(e.key) || holding.contains { e.key.hasPrefix($0) } }
        if let now { b.last = b.last.mapValues { min($0, now) } }
        return b
    }

    public mutating func record(_ items: [WaitingItem], at now: Date) {
        for item in items { last[item.id] = now }
    }
}

/// "Waiting 6 h: Save the cart". Minutes under an hour, days from two days on.
public func nudgeTitle(_ item: WaitingItem, now: Date, locale: Locale = .current) -> String {
    let minutes = max(0, Int(now.timeIntervalSince(item.since) / 60))
    if minutes < 60 { return coreText("Waiting %@ min: %@", table: "Alerts", shownNumber(minutes, locale), item.title) }
    if minutes < 48 * 60 { return coreText("Waiting %@ h: %@", table: "Alerts", shownNumber(minutes / 60, locale), item.title) }
    return coreText("Waiting %@ days: %@", table: "Alerts", shownNumber(minutes / (24 * 60), locale), item.title)
}
