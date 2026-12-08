import Foundation

public enum ListKind: String, CaseIterable, Sendable {
    case toDo = "To Do", ready = "Ready", building = "Building", verifying = "Verifying", needsYou = "Needs you", done = "Done"
    case backlog = "Backlog", discarded = "Discarded"
    public static let columns: [ListKind] = [.toDo, .ready, .building, .verifying, .needsYou, .done]

    /// From the name of a Trello list.
    public init?(listName: String) {
        if listName == "Needs Sergio" { self = .needsYou } else { self.init(rawValue: listName) }
    }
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
    /// Short link to project, for every card on the board, including Done cards too old to show.
    public var projectOf: [String: String] = [:]
    public init() {}

    public var projects: [String] { Set(projectOf.values).sorted() }
    public func links(project: String) -> Set<String> { Set(projectOf.filter { $0.value == project }.keys) }
    public func tasks(in kind: ListKind, project: String? = nil, topic: String? = nil) -> [TaskItem] {
        tasks.filter { $0.list == kind && (project == nil || $0.project == project) && (topic == nil || $0.topic == topic) }
    }
    public func columns(project: String? = nil, topic: String? = nil) -> [Column] {
        ListKind.columns.map { Column(kind: $0, tasks: tasks(in: $0, project: project, topic: topic)) }
    }
    public func running(project: String? = nil) -> [TaskItem] { tasks.filter { $0.running && (project == nil || $0.project == project) } }
    public func stuck(project: String? = nil) -> [TaskItem] { tasks.filter { $0.stuck != nil && (project == nil || $0.project == project) } }
    public func decisions(project: String? = nil) -> [Decision] { decisions.filter { project == nil || $0.card?.project == project } }
}

private let silenceLimit: TimeInterval = 30 * 60
private let doneDays = 7.0

/// `repos` are the ones the dispatcher serves, or nil when that is not known.
public func buildSnapshot(trello: [TrelloList], dispatcher: DispatcherData, t3: T3Activity?, comments: [String: [TrelloComment]] = [:], repos: Set<String>? = nil, now: Date) -> BoardSnapshot {
    var snapshot = BoardSnapshot()
    let lists = trello.compactMap { l in ListKind(listName: l.name).map { ($0, l.cards) } }
    // A finished dependency may be archived, so cards the dispatcher remembers count as known too.
    let known = Set(lists.flatMap { $0.1.map(\.shortLink) }).union(dispatcher.cards.values.map(\.shortLink))
    var freedBy: [String: Int] = [:]

    for (list, cards) in lists {
        for card in cards {
            let state = dispatcher.cards[card.id], (project, title) = parseTitle(card.name)
            snapshot.projectOf[card.shortLink] = project
            if list == .done, now.timeIntervalSince(state?.doneAt ?? card.lastActivity) > doneDays * 86_400 { continue }
            if list != .done && list != .discarded { for d in Set(dependencies(card.desc)) { freedBy[d, default: 0] += 1 } }
            let stuck = stuckReason(card, state, list: list, t3: t3, known: known, now: now)
            let active = state.map { isActive($0.phase) } ?? false
            let ignored = state == nil && (list == .ready || list == .toDo) && repos.map { r in !(repoLine(card.desc).map(r.contains) ?? false) } == true
            snapshot.tasks.append(TaskItem(
                id: card.id, shortLink: card.shortLink, url: card.url, project: project, title: title, topic: topic(desc: card.desc, labels: card.labels, title: title), list: list,
                phase: state?.phase, status: ignored ? "Not picked up" : status(state?.phase, in: list), running: active && stuck == nil && ListKind.columns.contains(list) && list != .done,
                stuck: stuck, since: state?.phaseAt ?? card.lastActivity, repo: state?.repo, pr: state?.pr))
        }
    }
    snapshot.decisions = orderDecisions(snapshot.tasks(in: .needsYou).map { task in
        let ask = latestAsk(comments[task.id] ?? [])
        var d = ask.map { classify(ask: $0.text, pr: task.pr) } ?? Decision(kind: .other, question: "No question was recorded. Open the card.", alternatives: [.openCard])
        d.card = task; d.askedAt = ask?.at ?? task.since; d.frees = freedBy[task.shortLink] ?? 0
        return d
    })
    return snapshot
}

private func isActive(_ phase: Phase) -> Bool { [.starting, .building, .ci, .verifying, .deciding].contains(phase) }

/// Why agents cannot get on with a card, or nil. Waiting for the user is never stuck, and neither is unknown activity.
public func stuckReason(_ card: TrelloCard, _ state: CardState?, list: ListKind, t3: T3Activity?, known: Set<String>, now: Date) -> String? {
    if list == .toDo, dependencies(card.desc).contains(where: { !known.contains($0) }) { return "Depends on a card that was not found" }
    guard let state else { return nil }
    if state.phase == .building, state.blocked >= 2 { return "Blocked \(state.blocked) times" }
    let thread: String? = switch state.phase {
    case .building: state.builder
    case .verifying: state.verifier
    case .deciding: state.decider
    default: nil
    }
    guard let thread, let last = t3?.threads[thread]?.updatedAt else { return nil }
    let silent = now.timeIntervalSince(last)
    return silent > silenceLimit ? "No activity for \(Int(silent / 60)) min" : nil
}

private func status(_ phase: Phase?, in list: ListKind) -> String {
    switch phase {
    case .starting: "Starting"
    case .building: "Builder working"
    case .ci: "Waiting for CI"
    case .verifying: "Second model reviewing"
    case .deciding: "Settling a question"
    case .waiting: "Waiting for another PR"
    case .asking: "Needs your answer"
    case .approval: "Ready to merge"
    case .done: "Merged"
    case .stopped: [.ready, .building, .verifying, .needsYou].contains(list) ? "Frozen" : "Stopped"
    case .unknown(let name): name
    case nil:
        switch list {
        case .toDo: "Getting ready"
        case .ready: "Starts next"
        case .needsYou: "Needs your answer"
        case .done: "Done"
        case .backlog: "Not started"
        case .discarded: "Dropped"
        case .building, .verifying: "Not tracked"
        }
    }
}
