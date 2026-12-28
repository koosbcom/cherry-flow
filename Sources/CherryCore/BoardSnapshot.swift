import Foundation

public enum ListKind: String, CaseIterable, Sendable {
    case toDo = "To Do", ready = "Ready", building = "Building", verifying = "Verifying", needsYou = "Needs you", done = "Done"
    case backlog = "Backlog", discarded = "Discarded"
    public static let columns: [ListKind] = [.toDo, .ready, .building, .verifying, .needsYou, .done]

    /// From the name of a Trello list.
    public init?(listName: String) {
        if listName == "Needs Sergio" { self = .needsYou } else { self.init(rawValue: listName) }
    }

    /// The column's name on screen, in the app's language. `rawValue` stays the list name that card parsing matches.
    public var title: String { coreText(rawValue, table: "Shell") }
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
    /// When the thread working on it last did something, if T3 can say.
    public var lastActivity: Date?
    public var repo: String?
    public var pr: URL?
    /// How its reviews went, once it has had one (step 7).
    public var loop: ReviewLoop? = nil
    /// The card's title exactly as it stands on the board, project and status suffix included. Empty when unknown.
    public var name: String = ""
    /// CF-412: made on its own, with no Topic:, Stage: or Promote: line and no feature set by hand.
    public var standalone: Bool = false
    /// CF-412: the repo on the card's `Repo:` line, and when the card last changed on the board.
    public var cardRepo: String? = nil
    /// CF-504: every repo named on the card's `Repo:` and `Repos:` lines, primary first.
    public var cardRepos: [String] = []
    public var cardActivity: Date? = nil
    /// CF-414: the stage on the card's `Stage:` line, and true when it has a `Promote:` line.
    public var stage: StageKind? = nil
    public var promote: Bool = false
    /// CF-414: the cards on its `Depends on:` line (CF ids or short links).
    public var dependsOn: [String] = []
    /// CF-468: the delivery on the card's `Refactor of:` line; set only on refactor cards.
    public var refactorOf: String? = nil
    /// CF-474: when the card was made, if the board says, and true when it is a lint rule's `Lint setup:` card.
    public var created: Date? = nil
    public var lintSetup: Bool = false
    /// CF-495: when the card finished, if the dispatcher recorded it.
    public var doneAt: Date? = nil
    public var cloneFailureCause: String? = nil
    /// CF-594: why the groomer failed to start, as the dispatcher wrote it, while the failure holds.
    public var groomFailureReason: String? = nil
    /// CF-594: "Preparation failed. Retrying at …" while the groomer's failure holds. Such a card counts as stuck whatever the Board line says.
    public var groomFailure: String? = nil
    /// CF-594: on a card whose preparation failed, the dependency warning computed as for any other card (missing or parked dependency).
    public var dependencyWarning: String? = nil

    /// What the Board card shows. Dependency messages always stay; a failed preparation only takes the place of "Getting ready".
    public var boardLine: String {
        guard groomFailure != nil else { return stuck ?? status }
        let lines = [status == groomFailure && dependencyWarning != nil ? nil : status, dependencyWarning].compactMap { $0 }
        return lines.joined(separator: "\n")
    }
}

public struct Column: Equatable, Sendable {
    public var kind: ListKind
    public var tasks: [TaskItem]
}

/// Everything the screens show, computed once so that counts cannot disagree.
public struct BoardSnapshot: Equatable, Sendable {
    public var tasks: [TaskItem] = []
    public var decisions: [Decision] = []
    /// Short link to project, for every card on the board, including Done cards too old to show.
    public var projectOf: [String: String] = [:]
    /// CF-412: Done standalone cards with a PR, including those too old to show; the release rule looks at these.
    /// CF-414: also every Done prod stage card and Done promote card with a PR, which a delivery's release reads.
    public var releaseCandidates: [TaskItem] = []
    public init() {}

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.tasks == rhs.tasks && lhs.decisions == rhs.decisions && lhs.projectOf == rhs.projectOf
            && lhs.releaseCandidates == rhs.releaseCandidates
            && lhs.decisions.lazy.map { $0.ask?.id }.elementsEqual(rhs.decisions.lazy.map { $0.ask?.id })
    }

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

/// The Board's read-only index for one snapshot. Cards are stored by list in the global and project views.
public struct BoardProjection: Sendable {
    public struct Topic: Hashable, Sendable {
        public let project: String
        public let name: String
    }

    public struct Selection: Sendable {
        public let project: String?
        public let topic: String?
        public let topics: [Topic]
        public let columns: [Column]
    }

    private struct Scope: Sendable {
        var columns = ListKind.columns.map { Column(kind: $0, tasks: []) }
        var topics: [Topic] = []
        var boardCount = 0
        var runningCount = 0
        var otherCounts: [ListKind: Int] = [:]

        mutating func append(_ task: TaskItem, column: Int?) {
            if task.running { runningCount += 1 }
            if let column {
                columns[column].tasks.append(task)
                boardCount += 1
            } else {
                otherCounts[task.list, default: 0] += 1
            }
        }
    }

    private static let columnIndex = Dictionary(uniqueKeysWithValues: ListKind.columns.enumerated().map { ($1, $0) })
    private static let empty = Scope()
    private let all: Scope
    private let projects: [String: Scope]

    public init(snapshot: BoardSnapshot) {
        var all = Scope()
        var projects: [String: Scope] = [:]
        var topics: Set<Topic> = []
        for task in snapshot.tasks {
            let column = Self.columnIndex[task.list]
            all.append(task, column: column)
            projects[task.project, default: Scope()].append(task, column: column)
            if column != nil, let name = task.topic { topics.insert(Topic(project: task.project, name: name)) }
        }
        all.topics = topics.sorted { ($0.project, $0.name) < ($1.project, $1.name) }
        for topic in all.topics { projects[topic.project, default: Scope()].topics.append(topic) }
        self.all = all
        self.projects = projects
    }

    private func scope(for project: String?) -> Scope {
        guard let project else { return all }
        return projects[project] ?? Self.empty
    }

    public func boardCount(project: String?) -> Int { scope(for: project).boardCount }
    public func runningCount(project: String?) -> Int { scope(for: project).runningCount }
    public func otherCount(in list: ListKind, project: String?) -> Int { scope(for: project).otherCounts[list, default: 0] }

    public func selection(project: String? = nil, topic: String? = nil) -> Selection {
        let scope = scope(for: project)
        let columns = topic.map { name in
            scope.columns.map { Column(kind: $0.kind, tasks: $0.tasks.filter { $0.topic == name }) }
        } ?? scope.columns
        return Selection(project: project, topic: topic, topics: scope.topics, columns: columns)
    }

    /// Reapply the latest selection when the snapshot changes, dropping a topic that no longer has cards on the Board.
    public func refreshing(_ selection: Selection) -> Selection {
        let topics = scope(for: selection.project).topics
        let topic = selection.topic.flatMap { name in topics.contains { $0.name == name } ? name : nil }
        return self.selection(project: selection.project, topic: topic)
    }
}

private let silenceLimit: TimeInterval = 30 * 60
private let doneWindow: TimeInterval = 7 * 86_400

/// `unread` are cards whose newest comments could not be fetched, so what we have may be an old question.
/// `features` were set by hand, by card id.
/// `repos` are the ones the dispatcher serves, or nil when that is not known.
public func buildSnapshot(trello: [TrelloList], dispatcher: DispatcherData, t3: T3Activity?, comments: [String: [TrelloComment]] = [:], unread: Set<String> = [], repos: Set<String>? = nil, features: [String: String] = [:], resolvedCards: Set<String> = [], now: Date) -> BoardSnapshot {
    var clock = BoardRefreshClock(now: now)
    return buildSnapshot(trello: trello, dispatcher: dispatcher, t3: t3, comments: comments, unread: unread,
                         repos: repos, features: features, resolvedCards: resolvedCards, clock: &clock)
}

func buildSnapshot(trello: [TrelloList], dispatcher: DispatcherData, t3: T3Activity?, comments: [String: [TrelloComment]],
                   unread: Set<String>, repos: Set<String>?, features: [String: String], resolvedCards: Set<String>, clock: inout BoardRefreshClock) -> BoardSnapshot {
    var snapshot = BoardSnapshot()
    let lists = trello.compactMap { l in ListKind(listName: l.name).map { ($0, l.cards) } }
    // A finished dependency may be archived, so cards the dispatcher remembers or CherryAgent resolved count as known too.
    // On Cherry Flow a card is also named by its CF id, which is the dispatcher's key.
    let known = Set(lists.flatMap { $0.1.flatMap { [$0.shortLink, $0.id] } })
        .union(dispatcher.cards.values.map(\.shortLink))
        .union(dispatcher.cards.keys)
        .union(resolvedCards)
    var freedBy: [String: Int] = [:]

    for (list, cards) in lists {
        for card in cards {
            var state = dispatcher.cards[card.id]
            let (project, title) = parseTitle(card.name)
            snapshot.projectOf[card.shortLink] = project
            let standalone = isStandaloneCard(desc: card.desc) && (features[card.id] ?? "").isEmpty
            // CF-412: every Done standalone card with a PR, however old, may still owe a release.
            let stage = stageLine(card.desc), promote = promoteLine(card.desc)
            if list == .done, (standalone && state?.pr != nil) || stage == .prod || (promote && state?.pr != nil) {
                var t = TaskItem(id: card.id, shortLink: card.shortLink, url: card.url, project: project, title: title,
                                 topic: standalone ? nil : feature(of: card, title: title, features), list: list,
                                 phase: state?.phase, status: taskStatus(state?.phase, in: list), running: false, stuck: nil, since: state?.phaseAt ?? card.lastActivity,
                                 lastActivity: nil, repo: state?.repo, pr: state?.pr, name: card.name, standalone: standalone)
                t.cardRepo = repoLine(card.desc); t.cardRepos = cardRepos(card.desc); t.cardActivity = card.lastActivity; t.stage = stage; t.promote = promote; t.dependsOn = cardDependencies(card.desc)
                t.refactorOf = refactorOfLine(card.desc)
                snapshot.releaseCandidates.append(t)
            }
            if list == .done {
                let cutoff = (state?.doneAt ?? card.lastActivity).addingTimeInterval(doneWindow)
                guard clock.now <= cutoff else { continue }
                clock.changes(after: cutoff)
            }
            if list != .done && list != .discarded { for d in Set(dependencies(card.desc)) { freedBy[d, default: 0] += 1 } }
            let cloneFailure = dispatcher.activeCloneFailure(for: card, in: list)
            let groomFailure = dispatcher.activeGroomFailure(for: card, in: list, clock: &clock)
            let groomFailed = groomFailure.map { groomFailedText(retryAt: $0.retryAt) }
            // The groomer only works on cards with no run of their own, so a leftover entry in `cards` says nothing about this card.
            // Other cards resolve their dependencies on this card's dispatcher phase, so the task keeps it.
            let dispatcherPhase = state?.phase
            if groomFailure != nil { state = nil }
            let stuck = cloneFailure == nil ? stuckReason(card, state, list: list, t3: t3, known: known, clock: &clock) : nil
            let active = state.map { isActive($0.phase) } ?? false
            let retryingReview = state?.head != nil && state?.head == state?.verifiedHead
            let ignored = state == nil && (list == .ready || list == .toDo) && repos.map { r in !(repoLine(card.desc).map(r.contains) ?? false) } == true
            let status = cloneFailure != nil ? coreText("Clone failed", table: "Shell")
                : ignored ? notPickedUp : groomFailed ?? taskStatus(state?.phase, in: list, waitingForReviewer: state?.waitingForReviewer == true, retryingReview: retryingReview)
            snapshot.tasks.append(TaskItem(
                id: card.id, shortLink: card.shortLink, url: card.url, project: project, title: title, topic: feature(of: card, title: title, features),
                list: cloneFailure == nil ? list : .needsYou, phase: dispatcherPhase, status: status,
                running: active && cloneFailure == nil && groomFailed == nil && stuck == nil && ListKind.columns.contains(list) && list != .done,
                stuck: stuck, since: cloneFailure?.attentionSince ?? state?.phaseAt ?? card.lastActivity, lastActivity: state.flatMap(currentThread).flatMap { t3?.threads[$0]?.updatedAt }, repo: state?.repo, pr: state?.pr,
                loop: list == .done ? nil : reviewLoop(id: card.id, shortLink: card.shortLink, state: state, events: dispatcher.events, comments: comments[card.id] ?? []), name: card.name,
                standalone: standalone, cardRepo: repoLine(card.desc), cardRepos: cardRepos(card.desc), cardActivity: card.lastActivity, stage: stage, promote: promote, dependsOn: cardDependencies(card.desc), refactorOf: refactorOfLine(card.desc),
                created: card.created, lintSetup: lintSetupRepo(card.desc) != nil, doneAt: state?.doneAt, cloneFailureCause: cloneFailure?.shownCause, groomFailureReason: groomFailure?.reason, groomFailure: groomFailed))
        }
    }
    snapshot.tasks = withGroomFailures(withWaits(snapshot.tasks))
    // Finished cards may be archived. The dispatcher still knows which business they belonged to.
    let byName = Dictionary(Set(snapshot.projectOf.values).map { ($0.lowercased(), $0) }, uniquingKeysWith: { a, _ in a })
    for s in dispatcher.cards.values where snapshot.projectOf[s.shortLink] == nil { snapshot.projectOf[s.shortLink] = s.business.flatMap { byName[$0.lowercased()] } }

    snapshot.decisions = orderDecisions(snapshot.tasks(in: .needsYou).map { task in
        let frees = (freedBy[task.shortLink] ?? 0) + (task.id == task.shortLink ? 0 : freedBy[task.id] ?? 0)
        if let cause = task.cloneFailureCause {
            var decision = Decision(kind: .other, question: task.status, reason: cause, alternatives: [.openCard], frees: frees, askedAt: task.since)
            decision.card = task
            decision.answer = .no(coreText("The dispatcher will retry automatically.", table: "Shell"))
            return decision
        }
        let stale = unread.contains(task.id), ask = stale ? nil : latestAsk(comments[task.id] ?? [])
        var d = ask.map { classify(ask: $0.text, pr: task.pr, project: task.project) } ?? Decision(kind: .other, question: stale ? coreText("The latest question could not be read. Open the card.", table: "Shell") : coreText("No question was recorded. Open the card.", table: "Shell"), alternatives: [.openCard])
        d.card = task; d.askedAt = ask?.at ?? task.since; d.frees = frees
        d.ask = ask
        d.answer = ask == nil ? .no(coreText("Without the question there is nothing to answer here.", table: "Shell")) : answerable(card: task.id, dispatcher: dispatcher, comments: comments[task.id] ?? [])
        return d
    })
    return snapshot
}

private func isActive(_ phase: Phase) -> Bool { [.starting, .building, .ci, .verifying, .deciding].contains(phase) }

/// The thread that should be busy now. CI runs on GitHub, so it has none.
private func currentThread(_ state: CardState) -> String? {
    switch state.phase {
    case .building: state.builder
    case .verifying: state.verifier
    case .deciding: state.decider
    default: nil
    }
}

/// Why agents cannot get on with a card, or nil. Waiting for the user is never stuck, and neither is unknown activity.
public func stuckReason(_ card: TrelloCard, _ state: CardState?, list: ListKind, t3: T3Activity?, known: Set<String>, now: Date) -> String? {
    var clock = BoardRefreshClock(now: now)
    return stuckReason(card, state, list: list, t3: t3, known: known, clock: &clock)
}

private func stuckReason(_ card: TrelloCard, _ state: CardState?, list: ListKind, t3: T3Activity?, known: Set<String>, clock: inout BoardRefreshClock) -> String? {
    if list == .toDo, dependencies(card.desc).contains(where: { !known.contains($0) }) { return coreText("Depends on a card that was not found", table: "Shell") }
    guard let state, ![.done, .discarded, .backlog].contains(list) else { return nil }
    if state.waitingForReviewer { return nil }
    if state.phase == .building, state.blocked >= 2 { return coreText("Blocked %@ times", table: "Shell", state.blocked.formatted()) }
    guard let thread = currentThread(state), let last = t3?.threads[thread]?.updatedAt else { return nil }
    // A card that just resumed has an old thread. Its silence starts when the phase did.
    let started = max(last, state.phaseAt ?? .distantPast)
    let cutoff = started.addingTimeInterval(silenceLimit)
    guard clock.now > cutoff else {
        clock.changes(after: cutoff)
        return nil
    }
    let minutes = Int(clock.now.timeIntervalSince(started) / 60)
    clock.changes(at: started.addingTimeInterval(Double(minutes + 1) * 60))
    return coreText("No activity for %@ min", table: "Shell", minutes.formatted())
}

/// Shown on the Board when a card in the dispatcher's repos has no dispatcher state yet.
var notPickedUp: String { coreText("Not picked up", table: "Shell") }

/// What a task is doing, as the Board and Overview show it.
func taskStatus(_ phase: Phase?, in list: ListKind, waitingForReviewer: Bool = false, retryingReview: Bool = false) -> String {
    if waitingForReviewer { return coreText("Waiting for reviewer quota", table: "Shell") }
    if phase == .ci, retryingReview { return coreText("Preparing another review", table: "Shell") }
    let text: String
    switch phase {
    case .starting: text = "Starting"
    case .building: text = "Builder working"
    case .ci: text = "Waiting for CI"
    case .verifying: text = "Second model reviewing"
    case .deciding: text = "Settling a question"
    case .waiting: text = "Waiting for another PR"
    case .asking: text = "Needs your answer"
    case .approval: text = "Ready to merge"
    case .done: text = "Merged"
    case .stopped: text = [.ready, .building, .verifying, .needsYou].contains(list) ? "Frozen" : "Stopped"
    case .unknown(let name): return name
    case nil:
        switch list {
        case .toDo: text = "Getting ready"
        case .ready: text = "Starts next"
        case .needsYou: text = "Needs your answer"
        case .done: text = "Done"
        case .backlog: text = "Not started"
        case .discarded: text = "Dropped"
        case .building, .verifying: text = "Not tracked"
        }
    }
    return coreText(text, table: "Shell")
}
