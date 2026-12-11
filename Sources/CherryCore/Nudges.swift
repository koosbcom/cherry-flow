import Foundation

/// The items to nudge now, given the settings, each project's factor, quiet hours and the book.
public func nudgesDue(_ items: [WaitingItem], settings: NudgeSettings, factors: [String: Double], book: NudgeBook, now: Date, calendar: Calendar = .current) -> [WaitingItem] { [] }
public func nudgeFactor(_ factor: Double?) -> Double { 1 }
public func isQuietTime(_ now: Date, settings: NudgeSettings, calendar: Calendar = .current) -> Bool { false }
public func nudgeTitle(_ item: WaitingItem, now: Date) -> String { "" }
extension NudgeBook {
    public func pruned(keeping items: [WaitingItem]) -> NudgeBook { self }
    public mutating func record(_ items: [WaitingItem], at now: Date) {}
}
