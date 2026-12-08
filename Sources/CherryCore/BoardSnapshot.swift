import Foundation

public enum ListKind: String, CaseIterable, Sendable {
    case toDo = "To Do", ready = "Ready", building = "Building", verifying = "Verifying", needsYou = "Needs you", done = "Done"
    case backlog = "Backlog", discarded = "Discarded"
    public static let columns: [ListKind] = []
}

public struct TaskItem: Equatable, Identifiable, Sendable {
    public var id: String
    public var shortLink: String
    public var url: URL
    public var project: String
    public var title: String
    public var topic: String?
    public var list: ListKind
    public var phase: Phase?
    public var status: String
    public var running: Bool
    public var stuck: String?
    public var since: Date?
    public var repo: String?
    public var pr: URL?
}

public struct Column: Equatable, Sendable {
    public var kind: ListKind
    public var tasks: [TaskItem]
}

/// Everything the screens show, computed once so that counts cannot disagree.
public struct BoardSnapshot: Sendable {
    public var tasks: [TaskItem] = []
    public var decisions: [Decision] = []
    public init() {}
    public func tasks(in kind: ListKind, project: String? = nil, topic: String? = nil) -> [TaskItem] { [] }
    public func columns(project: String? = nil, topic: String? = nil) -> [Column] { [] }
    public func running(project: String? = nil) -> [TaskItem] { [] }
    public func stuck(project: String? = nil) -> [TaskItem] { [] }
    public func decisions(project: String? = nil) -> [Decision] { [] }
}

public func buildSnapshot(trello: [TrelloList], dispatcher: DispatcherData, t3: T3Activity?, comments: [String: [TrelloComment]] = [:], now: Date) -> BoardSnapshot { BoardSnapshot() }
public func stuckReason(_ card: TrelloCard, _ state: CardState?, list: ListKind, t3: T3Activity?, known: Set<String>, now: Date) -> String? { nil }
