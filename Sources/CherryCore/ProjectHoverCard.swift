import Foundation

/// What the project's hover card offers, in the order it shows them.
public enum ProjectCardAction: Equatable, Sendable, CaseIterable {
    case rules, credentials, rename, addRepo, delete
}

/// CF-427: what the card says about the project besides its rules, each shown only when the app knows it.
public enum HoverCardFactKind: Equatable, Sendable {
    case repos, folders, activeCards
}

public struct HoverCardRepoLink: Equatable, Sendable {
    public let name: String
    public let url: URL
}

/// One fact line: its kind (the view gives the label and icon), its value, and how many items it counts.
public struct HoverCardFact: Equatable, Sendable {
    public var kind: HoverCardFactKind
    public var value: String
    public var count: Int
    public var repoLinks: [HoverCardRepoLink]

    public init(kind: HoverCardFactKind, value: String, count: Int, repoLinks: [HoverCardRepoLink] = []) {
        self.kind = kind
        self.value = value
        self.count = count
        self.repoLinks = repoLinks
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

/// CF-497: the hover card's width and button spacing, shared with `ProjectHoverCardView` so tests check
/// the exact room the common actions get on one row.
public enum HoverCardLayout {
    public static let width: Double = 360
    public static let padding: Double = 16
    public static let buttonHorizontalPadding: Double = 10
    public static let buttonSpacing: Double = 8
    public static var innerWidth: Double { width - 2 * padding }
}

/// How many linked folders the card names before "+N more".
private let hoverCardFolderLimit = 2

/// Whether a project's hover card (and context menu) offers Add repo…. The sample board registers nothing, and
/// "Other" holds cards with no project, so neither can take a repo.
public func canAddRepoToProject(_ project: String, sample: Bool) -> Bool {
    !sample && !sameName(project, "Other")
}

/// The card for `project`: the rules summary, or "No rules yet", then the actions the board allows.
/// The sample board has no credentials or add-repo; a project the owner cannot edit has no rename or delete.
/// `repos` is the project's saved GitHub list. Empty repo and folder lists and unknown card counts leave their facts out.
public func projectHoverCard(project: String, rules: ProjectRules?, canEdit: Bool, canCredentials: Bool,
                             canAddRepo: Bool = false,
                             repos: [String] = [], folders: [String] = [], activeCards: Int? = nil) -> HoverCardContent {
    let summary = projectRulesSummary(rules)
    let lines = summary.isEmpty ? [coreText("No rules yet", table: "ProjectRules")] : summary
    let actions = ProjectCardAction.allCases.filter { action in
        switch action {
        case .rules: return true
        case .credentials: return canCredentials
        case .addRepo: return canAddRepo
        case .rename, .delete: return canEdit
        }
    }
    var facts: [HoverCardFact] = []
    let repoLinks = repos.compactMap { name -> HoverCardRepoLink? in
        guard (try? validateGitHubRepo(name)) != nil, let url = URL(string: "https://github.com/\(name)") else { return nil }
        return HoverCardRepoLink(name: name, url: url)
    }
    if !repoLinks.isEmpty {
        facts.append(HoverCardFact(kind: .repos, value: repoLinks.map(\.name).joined(separator: ", "),
                                   count: repoLinks.count, repoLinks: repoLinks))
    }
    let namedFolders = folders.filter { !$0.isEmpty }
    if !namedFolders.isEmpty {
        var value = namedFolders.prefix(hoverCardFolderLimit).joined(separator: ", ")
        if namedFolders.count > hoverCardFolderLimit { value += " " + coreText("+%lld more", table: "ProjectRules", namedFolders.count - hoverCardFolderLimit) }
        facts.append(HoverCardFact(kind: .folders, value: value, count: namedFolders.count))
    }
    if let activeCards, activeCards >= 0 {
        facts.append(HoverCardFact(kind: .activeCards, value: String(activeCards), count: activeCards))
    }
    return HoverCardContent(project: project, facts: facts, lines: lines, actions: actions)
}

/// Display names for a project's linked plain folders on the hover card: last path component, or `parent/name` when two
/// linked folders share the same last component.
public func hoverCardFolders(_ folders: [String]) -> [String] {
    let clean = folders.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.map(normalizeLinkedFolder)
    let counts = Dictionary(grouping: clean) { URL(fileURLWithPath: $0).lastPathComponent.lowercased() }.mapValues(\.count)
    return clean.map { path in
        let url = URL(fileURLWithPath: path)
        let name = url.lastPathComponent
        guard (counts[name.lowercased()] ?? 0) > 1 else { return name.isEmpty ? path : name }
        let parent = url.deletingLastPathComponent().lastPathComponent
        return parent.isEmpty || parent == "/" ? path : "\(parent)/\(name)"
    }
}

/// How many of the project's cards are on the board and not done, or nil while the board has not been read.
/// Once it has, a project whose cards are all done or gone counts zero.
public func hoverCardActiveCards(_ tasks: [TaskItem], project: String, boardLoaded: Bool) -> Int? {
    guard boardLoaded else { return nil }
    return tasks.filter { $0.project == project && ListKind.columns.contains($0.list) && $0.list != .done }.count
}

/// The text size of the card for each Dynamic Type step, from xSmall to accessibility5, relative to the default (large).
/// macOS text styles keep their size whatever the setting, so the card scales its fonts itself (body 17 pt ratios).
public let hoverCardTextScales: [Double] = [14, 15, 16, 17, 19, 21, 23, 28, 33, 40, 47, 53].map { $0 / 17 }

public func hoverCardTextScale(step: Int) -> Double {
    hoverCardTextScales[min(max(step, 0), hoverCardTextScales.count - 1)]
}

/// What choosing an action does, so the view only carries it out.
public enum ProjectCardEffect: Equatable, Sendable {
    case openRules(String), openCredentials(String), addRepo(String), rename(String), delete(String)
}

public func projectCardEffect(_ action: ProjectCardAction, project: String) -> ProjectCardEffect {
    switch action {
    case .rules: return .openRules(project)
    case .credentials: return .openCredentials(project)
    case .addRepo: return .addRepo(project)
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
