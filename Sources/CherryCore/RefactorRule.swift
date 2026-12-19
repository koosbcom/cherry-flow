import Foundation

// CF-468: a project with the refactor rule on gets one refactor card per finished delivery, per repo it merged. The app
// re-reads the board on every refresh, so `refactor-cards.json` keeps, per project and delivery, when the end was first seen
// and when a card was started; a card with a `Refactor of:` line is a refactor card and never forms a delivery of its own.

/// `refactor-cards.json`: `{"<project>\n<deliverable id>": {"finishedSeenAt": …, "startedAt": …, "card": …}}`.
public struct RefactorLedger: Codable, Equatable, Sendable {
    public struct Entry: Codable, Equatable, Sendable {
        /// The first refresh that saw the delivery finished, when the dispatcher had no `doneAt` for it.
        public var finishedSeenAt: Date?
        /// Written before the refactor card is created, so a crash between the two never makes a second card.
        public var startedAt: Date?
        /// The refactor card's id, once created.
        public var card: String?
        public init(finishedSeenAt: Date? = nil, startedAt: Date? = nil, card: String? = nil) {
            self.finishedSeenAt = finishedSeenAt; self.startedAt = startedAt; self.card = card
        }
    }

    public var entries: [String: Entry]

    public init(entries: [String: Entry] = [:]) { self.entries = entries }

    public subscript(project project: String, deliverable deliverable: String) -> Entry? {
        get { entries[refactorKey(project: project, deliverable: deliverable)] }
        set { entries[refactorKey(project: project, deliverable: deliverable)] = newValue }
    }

    public init(from decoder: any Decoder) throws { entries = try decoder.singleValueContainer().decode([String: Entry].self) }
    public func encode(to encoder: any Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(entries)
    }

    /// A missing or unreadable file means an empty ledger, never an error.
    public static func load(url: URL) -> RefactorLedger {
        guard let data = try? Data(contentsOf: url), let ledger = try? ledgerDecoder.decode(RefactorLedger.self, from: data) else { return RefactorLedger() }
        return ledger
    }

    /// Writes the whole ledger atomically, creating the folder if needed.
    public func save(url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try ledgerEncoder.encode(self).write(to: url, options: .atomic)
    }
}

private let ledgerEncoder: JSONEncoder = {
    let e = JSONEncoder()
    e.dateEncodingStrategy = .iso8601
    e.outputFormatting = [.prettyPrinted, .sortedKeys]
    return e
}()
private let ledgerDecoder: JSONDecoder = {
    let d = JSONDecoder()
    d.dateDecodingStrategy = .iso8601
    return d
}()

/// The ledger's key: one refactor per project and delivery.
public func refactorKey(project: String, deliverable: String) -> String { project + "\n" + deliverable }

/// The ledger's place, next to `project-rules.json`.
public func refactorLedgerURL(home: URL) -> URL {
    home.appendingPathComponent("Library/Application Support/Cherry Flow/refactor-cards.json")
}

/// One refactor card to make: a finished delivery and one repo it merged.
public struct RefactorJob: Equatable, Hashable, Sendable {
    public var project: String
    public var deliverable: String
    public var feature: String
    public var repo: String
    /// When the delivery finished, as `deliveryFinishedAt` read it.
    public var finishedAt: Date
    public init(project: String, deliverable: String, feature: String, repo: String, finishedAt: Date) {
        self.project = project; self.deliverable = deliverable; self.feature = feature; self.repo = repo; self.finishedAt = finishedAt
    }
    /// Project + delivery, the same for every repo of the delivery.
    public var key: String { refactorKey(project: project, deliverable: deliverable) }
}

/// The delivery id on the card's `Refactor of:` line, or nil.
public func refactorOfLine(_ desc: String) -> String? {
    desc.firstMatch(of: /(?m)^[ \t]*Refactor of:[ \t]*(\S+)/).map { String($0.1) }
}

/// True when the card is a refactor card: it has a `Refactor of:` line.
public func isRefactorCard(desc: String) -> Bool { refactorOfLine(desc) != nil }

/// When the delivery finished, or nil while it has not. With a prod stage (`deliveryProdStage`), it ends with its prod card
/// in Done; without one, when it has at least one card and every card is in Done, refactor and dropped cards left out.
/// The time is the prod card's `doneAt` (the latest `doneAt` without a prod stage); when one is missing, the ledger's
/// `finishedSeenAt`, written as `now` on the first refresh that sees the delivery finished.
public func deliveryFinishedAt(deliverable d: Deliverable, tasks: [TaskItem], dispatcher: DispatcherData, ledger: inout RefactorLedger, now: Date) -> Date? {
    let byId = Dictionary(tasks.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
    let doneAt: Date?
    if let stage = deliveryProdStage(d), let prod = stage.card {
        guard isDone(prod, d, byId) else { return nil }
        doneAt = dispatcher.cards[prod]?.doneAt
    } else {
        let counted = deliveryCards(d, byId)
        guard !counted.isEmpty, counted.allSatisfy({ isDone($0, d, byId) }) else { return nil }
        let times = counted.map { dispatcher.cards[$0]?.doneAt }
        doneAt = times.contains(nil) ? nil : times.compactMap { $0 }.max()
    }
    if let doneAt { return doneAt }
    var entry = ledger[project: d.project, deliverable: d.id] ?? RefactorLedger.Entry()
    if let seen = entry.finishedSeenAt { return seen }
    entry.finishedSeenAt = now
    ledger[project: d.project, deliverable: d.id] = entry
    return now
}

/// The refactor cards a refresh should make: for each delivery of a project with refactor on that finished at or after
/// `refactorSince`, with no `startedAt` in the ledger and no `Refactor of: <id>` card on the board, one job per distinct repo
/// (compared case-insensitively) its cards merged. A delivery with nothing merged makes none.
public func dueRefactors(deliverables: [Deliverable], tasks: [TaskItem], dispatcher: DispatcherData, rules: ProjectRulesBook,
                         ledger: inout RefactorLedger, now: Date) -> [RefactorJob] {
    let made = Set(tasks.compactMap(\.refactorOf))
    let byId = Dictionary(tasks.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
    var jobs: [RefactorJob] = []
    for d in deliverables {
        guard let rule = rules[d.project], rule.refactor, !made.contains(d.id),
              ledger[project: d.project, deliverable: d.id]?.startedAt == nil,
              let finished = deliveryFinishedAt(deliverable: d, tasks: tasks, dispatcher: dispatcher, ledger: &ledger, now: now),
              ruleActive(since: rule.refactorSince, at: finished) else { continue }
        for repo in mergedRepos(d, byId, dispatcher) {
            jobs.append(RefactorJob(project: d.project, deliverable: d.id, feature: d.feature, repo: repo, finishedAt: finished))
        }
    }
    return jobs
}

/// The delivery's own cards: dropped and refactor cards left out.
private func deliveryCards(_ d: Deliverable, _ byId: [String: TaskItem]) -> [String] {
    d.cards.filter { $0.value.stage != .dropped && byId[$0.key]?.refactorOf == nil }.keys.sorted()
}

/// The board's list wins; a card gone from the board counts as the delivery last saw it.
private func isDone(_ id: String, _ d: Deliverable, _ byId: [String: TaskItem]) -> Bool {
    if let t = byId[id] { return t.list == .done }
    return d.cards[id]?.stage == .done
}

/// The repos the delivery's cards in Done merged a PR into, first spelling kept, plus the `Merged:` lines of a single-PR
/// delivery's prod stage note.
private func mergedRepos(_ d: Deliverable, _ byId: [String: TaskItem], _ dispatcher: DispatcherData) -> [String] {
    var repos: [String] = []
    func add(_ repo: String) { if !repos.contains(where: { $0.lowercased() == repo.lowercased() }) { repos.append(repo) } }
    for id in deliveryCards(d, byId) where isDone(id, d, byId) {
        let t = byId[id], s = dispatcher.cards[id]
        guard let pr = t?.pr ?? s?.pr, let repo = t?.repo ?? t?.cardRepo ?? s?.repo ?? pullRequestRepo(pr) else { continue }
        add(repo)
    }
    if d.isSinglePR, let note = deliveryProdStage(d)?.note {
        for ref in rolloutMerged(comments: [], stageNote: note)?.merged ?? [] { add(ref.repo) }
    }
    return repos
}
