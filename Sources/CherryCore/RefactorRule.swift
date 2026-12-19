import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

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
        /// The refactor card's id, once created; with two repos, both ids, comma separated.
        public var card: String?
        /// CF-470: why no card was made, with `startedAt` as the time, such as `no files`. A skipped delivery is never retried.
        public var skipped: String?
        public init(finishedSeenAt: Date? = nil, startedAt: Date? = nil, card: String? = nil, skipped: String? = nil) {
            self.finishedSeenAt = finishedSeenAt; self.startedAt = startedAt; self.card = card; self.skipped = skipped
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
              ledger[project: d.project, deliverable: d.id]?.startedAt == nil, ledger[project: d.project, deliverable: d.id]?.skipped == nil,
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
    for m in mergedPRs(d, byId, dispatcher) where !repos.contains(where: { $0.lowercased() == m.repo.lowercased() }) { repos.append(m.repo) }
    return repos
}

/// Each merged PR of the delivery with the repo it counts for, in card order, then the `Merged:` lines. The number is nil
/// when the PR link names none.
private func mergedPRs(_ d: Deliverable, _ byId: [String: TaskItem], _ dispatcher: DispatcherData) -> [(repo: String, number: Int?)] {
    var out: [(repo: String, number: Int?)] = []
    for id in deliveryCards(d, byId) where isDone(id, d, byId) {
        let t = byId[id], s = dispatcher.cards[id]
        guard let pr = t?.pr ?? s?.pr, let repo = t?.repo ?? t?.cardRepo ?? s?.repo ?? pullRequestRepo(pr) else { continue }
        out.append((repo, pullRequestNumber(pr)))
    }
    if d.isSinglePR, let note = deliveryProdStage(d)?.note {
        for ref in rolloutMerged(comments: [], stageNote: note)?.merged ?? [] { out.append((ref.repo, ref.number)) }
    }
    return out
}

/// The number in a GitHub PR link, or nil.
private func pullRequestNumber(_ url: URL) -> Int? {
    let parts = url.path.split(separator: "/")
    guard parts.count >= 4, parts[2] == "pull" else { return nil }
    return Int(parts[3])
}

// MARK: CF-470: the refactor card

/// The name CherryAgent records as the card's author.
public let refactorAgentName = "refactor rule"

/// The longest desc a new To Do card may have, as `toDoProblems` counts it.
public let refactorDescLimit = 8_000

/// The delivery's merged PRs in the job's repo (compared case-insensitively), each once, in the order they were found.
public func refactorPRs(job: RefactorJob, deliverable d: Deliverable, tasks: [TaskItem], dispatcher: DispatcherData) -> [Int] {
    let byId = Dictionary(tasks.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
    var numbers: [Int] = []
    for m in mergedPRs(d, byId, dispatcher) where m.repo.lowercased() == job.repo.lowercased() {
        if let n = m.number, !numbers.contains(n) { numbers.append(n) }
    }
    return numbers
}

/// The files the PRs changed, each once, in the order gh lists them. One `gh pr view` per PR, one at a time; a PR that
/// cannot be read adds nothing.
public func refactorFiles(repo: String, prs: [Int], runner: any CommandRunner, in dir: URL = FileManager.default.temporaryDirectory) -> [String] {
    struct View: Decodable { struct File: Decodable { var path: String }; var files: [File] }
    var files: [String] = [], seen: Set<String> = []
    for n in prs {
        let r = runner.run(["gh", "pr", "view", String(n), "--repo", repo, "--json", "files"], in: dir)
        guard r.status == 0, let view = try? JSONDecoder().decode(View.self, from: Data(r.out.utf8)) else { continue }
        for f in view.files where !f.path.isEmpty && seen.insert(f.path).inserted { files.append(f.path) }
    }
    return files
}

/// The refactor card's title.
public func refactorCardTitle(project: String, feature: String, repo: String) -> String {
    "[\(project)] Refactor \(feature) in \(repo)"
}

/// The refactor card's contract, in English: the files go on the `Path:` line, as many as fit in `refactorDescLimit`, the
/// rest counted as `+N files`. Never called with no files. It has no `Topic:` line, so the card stays a standalone card and
/// never joins the delivered feature, which would show it in progress again.
public func refactorCardDesc(project: String, repo: String, deliverable: String, files: [String]) -> String {
    func desc(_ shown: Int) -> String {
        var path = files.prefix(shown).joined(separator: ", ")
        if shown < files.count { path += (shown > 0 ? ", " : "") + "+\(files.count - shown) files" }
        let lines = [
            "Type: build",
            "Repo: \(repo) · Path: \(path)",
            "Refactor of: \(deliverable)",
            "Depends on: none",
            "Needs access: none",
            "",
            "## Goal",
            "Refactor the code that delivery \(deliverable) of \(project) changed in \(repo), with no change in behaviour.",
            "",
            "## Scope",
            "Only these files, no behaviour change, every test green, small diff; any change outside the list is refused.",
            "The list is the Path line above: the files the delivery's merged PRs changed.",
            "",
            "## Acceptance criteria",
            "- The diff changes only files on the Path line.",
            "- No behaviour change: every test that passed before still passes, and no test is edited to make it pass.",
            "- The diff is small: one kind of cleanup at a time, no new features and no new dependencies.",
            "- Required checks green; PR merged.",
            "",
            "## Verify",
            "The repo's own build, test and lint commands, as its AGENTS.md lists them, all green.",
        ]
        return lines.joined(separator: "\n")
    }
    let fits = { (shown: Int) in desc(shown).utf16.count <= refactorDescLimit }
    if fits(files.count) { return desc(files.count) }
    // The most files that still fit: the desc grows with each file, so the answer is the last count that fits.
    var low = 0, high = files.count
    while low < high {
        let mid = (low + high + 1) / 2
        if fits(mid) { low = mid } else { high = mid - 1 }
    }
    return desc(low)
}

extension CherryWriter {
    /// `POST agent/tasks`: a card made by the named agent, with the checks agents get.
    public func createTask(list: ListKind, title: String, desc: String, agent: String) -> URLRequest {
        struct Body: Encodable { var list: String; var title: String; var desc: String; var agent: String }
        var c = URLComponents()
        c.scheme = "http"; c.host = agentHost; c.path = "/agent/tasks"
        var r = URLRequest(url: c.url!)
        r.httpMethod = "POST"
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.httpBody = try? JSONEncoder().encode(Body(list: list.rawValue, title: title, desc: desc, agent: agent))
        return r
    }
}
