import Foundation

/// What the project's hover card offers, in the order it shows them.
public enum ProjectCardAction: Equatable, Sendable, CaseIterable {
    case rules, credentials, rename, delete
}

/// CF-427: what the card says about the project besides its rules, each shown only when the app knows it.
public enum HoverCardFactKind: Equatable, Sendable {
    case repos, activeCards
}

/// One fact line: its kind (the view gives the label and icon), its value, and how many items it counts.
public struct HoverCardFact: Equatable, Sendable {
    public var kind: HoverCardFactKind
    public var value: String
    public var count: Int

    public init(kind: HoverCardFactKind, value: String, count: Int) {
        self.kind = kind
        self.value = value
        self.count = count
    }
}

/// The hover card of one project: facts, short rule lines and the actions this board allows.
public struct HoverCardContent: Equatable, Sendable {
    public var project: String
    public var facts: [HoverCardFact]
    public var lines: [String]
    public var actions: [ProjectCardAction]

    public init(project: String, facts: [HoverCardFact] = [], lines: [String], actions: [ProjectCardAction]) {
        self.project = project
        self.facts = facts
        self.lines = lines
        self.actions = actions
    }

    /// The everyday actions, in one row; Rules… leads it.
    public var commonActions: [ProjectCardAction] { actions.filter { $0 != .delete } }
    /// Delete… on its own, away from the common row (HIG: keep a destructive action apart).
    public var destructiveAction: ProjectCardAction? { actions.contains(.delete) ? .delete : nil }
}

/// How many repos the card names before "+N more"; the rest would push the card wider or taller.
public let hoverCardRepoLimit = 2

/// The card for `project`: the rules summary, or "No rules yet", then the actions the board allows.
/// The sample board has no credentials; a project the owner cannot edit has no rename or delete.
/// `repos` and `activeCards` add a fact line each when known: no repo, or a nil count, leaves the line out.
public func projectHoverCard(project: String, rules: ProjectRules?, canEdit: Bool, canCredentials: Bool,
                             repos: [String] = [], activeCards: Int? = nil) -> HoverCardContent {
    let summary = projectRulesSummary(rules)
    let lines = summary.isEmpty ? [coreText("No rules yet", table: "ProjectRules")] : summary
    let actions = ProjectCardAction.allCases.filter { action in
        switch action {
        case .rules: return true
        case .credentials: return canCredentials
        case .rename, .delete: return canEdit
        }
    }
    var facts: [HoverCardFact] = []
    let named = repos.filter { !$0.isEmpty }
    if !named.isEmpty {
        var value = named.prefix(hoverCardRepoLimit).joined(separator: ", ")
        if named.count > hoverCardRepoLimit { value += " " + coreText("+%lld more", table: "ProjectRules", named.count - hoverCardRepoLimit) }
        facts.append(HoverCardFact(kind: .repos, value: value, count: named.count))
    }
    if let activeCards, activeCards >= 0 {
        facts.append(HoverCardFact(kind: .activeCards, value: String(activeCards), count: activeCards))
    }
    return HoverCardContent(project: project, facts: facts, lines: lines, actions: actions)
}

/// The repos the card names: the ones registered for the project (config.json or Add repo…) and the ones its cards use.
/// The plan check's fallback to every served repo is left out, so a project with neither shows no repo line.
public func hoverCardRepos(_ repos: [ProjectRepo], cardRepos: Set<String>) -> [String] {
    let cards = Set(cardRepos.map { $0.lowercased() })
    return repos.filter { $0.source != .cards || cards.contains($0.repo.lowercased()) }.map(\.repo)
}

/// What choosing an action does, so the view only carries it out.
public enum ProjectCardEffect: Equatable, Sendable {
    case openRules(String), openCredentials(String), rename(String), delete(String)
}

public func projectCardEffect(_ action: ProjectCardAction, project: String) -> ProjectCardEffect {
    switch action {
    case .rules: return .openRules(project)
    case .credentials: return .openCredentials(project)
    case .rename: return .rename(project)
    case .delete: return .delete(project)
    }
}

/// Pointer and key events that move the hover card.
public enum HoverCardEvent: Equatable, Sendable {
    case enterRow, leaveRow, enterCard, leaveCard, escape, clickOutside, actionChosen
}

/// When the hover card opens and closes. Pure: every event carries its time, and the view asks `isOpen(at:)` and
/// schedules a `tick(at:)` at `nextDeadline`. A delay on both sides keeps a quick pass from opening the card and lets the
/// pointer cross from the row to the card; `.onHover` can miss an exit on a fast move, so the next event settles any
/// deadline already passed. Esc, a click outside and an action close at once (WCAG 1.4.13: dismissible, hoverable, persistent).
public struct HoverCardTimer: Equatable, Sendable {
    public static let openDelay: TimeInterval = 0.4
    public static let closeDelay: TimeInterval = 0.3

    private var inRow = false
    private var inCard = false
    private var openAt: Date?
    private var closeAt: Date?
    /// The open deadline has been reached and settled by an event or a tick.
    private var opened = false

    public init() {}

    /// Open once the open deadline has passed and until the close deadline, if any.
    public func isOpen(at now: Date) -> Bool {
        guard let openAt, now >= openAt else { return false }
        if let closeAt, now >= closeAt { return false }
        return true
    }

    /// The next time the answer of `isOpen(at:)` changes on its own, or nil when only an event can change it.
    public var nextDeadline: Date? {
        if let closeAt { return closeAt }
        return opened ? nil : openAt
    }

    /// Settles any deadline that has passed by `now`; the view calls it at `nextDeadline`.
    public mutating func tick(at now: Date) {
        if let closeAt, now >= closeAt { reset(); return }
        if let openAt, now >= openAt { opened = true }
    }

    public mutating func handle(_ event: HoverCardEvent, at now: Date) {
        tick(at: now)
        switch event {
        case .enterRow:
            inRow = true
            closeAt = nil
            // A pending open restarts from this entry: an earlier exit may have been missed.
            if !opened { openAt = now.addingTimeInterval(Self.openDelay) }
        case .leaveRow:
            inRow = false
            leftOne(at: now)
        case .enterCard:
            // Only an open card can be entered; a late enter after it closed changes nothing.
            guard opened else { return }
            inCard = true
            closeAt = nil
        case .leaveCard:
            inCard = false
            leftOne(at: now)
        case .escape, .clickOutside, .actionChosen:
            // Closed until the pointer enters the row again. The card is gone, so the pointer is in neither area: its
            // leave may never arrive.
            reset()
        }
    }

    /// The pointer left the row or the card: before opening, a pass cancels the open; once open, leaving both starts the close.
    private mutating func leftOne(at now: Date) {
        guard !inRow, !inCard else { return }
        if opened {
            // A repeated leave keeps the first deadline.
            if closeAt == nil { closeAt = now.addingTimeInterval(Self.closeDelay) }
        } else {
            openAt = nil
        }
    }

    private mutating func reset() {
        inRow = false
        inCard = false
        openAt = nil
        closeAt = nil
        opened = false
    }
}
