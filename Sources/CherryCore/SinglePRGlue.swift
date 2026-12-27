import Foundation

// CF-277: when a task of a single PR deliverable finishes, the app opens (or finds) the single PR of that task's repo and
// rewrites its body from the dispatcher's state. The app only calls these; the `gh` calls live in SinglePR.swift (CF-274).
// Nothing here merges: the production rollout does that.

/// One thing to do on a repo's single PR.
public enum SinglePRAction: Equatable, Sendable {
    /// Find the open single PR, or open it as a draft.
    case ensure(repo: String)
    /// Rewrite its body with a section per finished task.
    case updateBody(repo: String)
}

/// The feature's stage cards, which never count as tasks.
private func stageCards(_ d: Deliverable) -> Set<String> {
    Set(d.stages.compactMap(\.card) + d.history.compactMap(\.card) + [d.rollout].compactMap { $0 })
}

/// A task card of `d`: not a stage card, and not discarded on the board (the dispatcher may still say done).
private func isTask(_ id: String, of d: Deliverable, stages: Set<String>) -> Bool {
    guard let seen = d.cards[id], seen.stage != .dropped else { return false }
    return !stages.contains(id)
}

/// What to do now: for every repo where a task of `d` reached done since `seen`, an `.ensure` and an `.updateBody`, repos
/// in name order. `repos` gives each card's `owner/name` (the dispatcher's `CardState.repo`). Empty with the mode off, so
/// a repo with no finished task gets no PR.
public func singlePRStep(for d: Deliverable, doneCards: Set<String>, seen: Set<String>, repos: [String: String]) -> [SinglePRAction] {
    guard d.isSinglePR else { return [] }
    let stages = stageCards(d)
    let fresh = doneCards.subtracting(seen).filter { isTask($0, of: d, stages: stages) }
    let touched = Set(fresh.compactMap { repos[$0] }.filter { !$0.isEmpty })
    return touched.sorted().flatMap { [SinglePRAction.ensure(repo: $0), .updateBody(repo: $0)] }
}

/// The last verifier result the dispatcher wrote on the card: "Verifier PASS …", "Verifier: FAIL (send-back …)", or the
/// scoped review's "Scoped verifier PASS …". Nil when no comment says.
public func recordedVerdict(_ comments: [TrelloComment]) -> String? {
    var found: String?
    for c in comments.sorted(by: { $0.at < $1.at }) {
        let line = c.text.prefix { $0 != "\n" }
        guard line.hasPrefix("Dispatcher | "), let m = line.firstMatch(of: /(?i:verifier):? (PASS|FAIL)\b/) else { continue }
        found = String(m.1)
    }
    return found
}

/// The review verdict of a finished task: the recorded one, with the ledger's counts after it. Nil when nothing was
/// recorded. Goes to the PR body on GitHub, so it stays English.
func singlePRVerdict(_ state: CardState, recorded: String?) -> String? {
    guard let recorded else { return nil }
    var parts = [recorded]
    let fixed = state.ledger.filter { $0.status == "fixed" }.count, open = state.ledger.filter(\.isOpen).count
    if fixed > 0 { parts.append(fixed == 1 ? "1 finding fixed" : "\(fixed) findings fixed") }
    if open > 0 { parts.append(open == 1 ? "1 finding left open" : "\(open) findings left open") }
    return parts.joined(separator: ", ")
}

/// The finished tasks of `d` in `repo`, in the order they finished, each with its own PR's commits and its review. Stage
/// cards, other repos' tasks and unfinished ones are left out. `titles` (card id to title) wins over the deliverable's.
/// `comments` (card id to its Trello comments) give each task's recorded verdict.
public func singlePRTasks(for d: Deliverable, repo: String, dispatcher: DispatcherData, titles: [String: String],
                          comments: [String: [TrelloComment]] = [:], runner: any CommandRunner) async throws -> [SinglePRTask] {
    let done = singlePRTaskStates(for: d, repo: repo, dispatcher: dispatcher)
    return try done.map { id, s in
        let number = s.pr.flatMap { Int($0.lastPathComponent) }
        let commits = try number.map { try singlePRTaskCommits(repo: repo, pr: $0, runner: runner) } ?? []
        return SinglePRTask(card: id, title: titles[id] ?? d.cards[id]?.title ?? id, pr: s.pr, commits: commits,
                            reviews: s.reviews, verdict: singlePRVerdict(s, recorded: recordedVerdict(comments[id] ?? [])))
    }
}

/// The cards `singlePRTasks` puts in the body of `repo`'s PR, in the order they finished.
public func singlePRTaskCards(for d: Deliverable, repo: String, dispatcher: DispatcherData) -> [String] {
    singlePRTaskStates(for: d, repo: repo, dispatcher: dispatcher).map(\.0)
}

private func singlePRTaskStates(for d: Deliverable, repo: String, dispatcher: DispatcherData) -> [(String, CardState)] {
    let stages = stageCards(d)
    return d.cards.keys.compactMap { id -> (String, CardState)? in
        guard isTask(id, of: d, stages: stages), let s = dispatcher.cards[id], s.phase == .done, s.repo == repo else { return nil }
        return (id, s)
    }.sorted { a, b in
        // Finished first comes first; a missing time goes last, then card id breaks ties.
        switch (a.1.doneAt, b.1.doneAt) {
        case let (x?, y?) where x != y: return x < y
        case (_?, nil): return true
        case (nil, _?): return false
        default: return a.0.localizedStandardCompare(b.0) == .orderedAscending
        }
    }
}

/// The jobs asked for each "deliverable|repo", numbered in order. A queued job that is no longer the newest one does
/// nothing when its turn comes: the newer job holds the same cards and more.
public struct SinglePRJobs: Sendable {
    private var newest: [String: Int] = [:]
    public init() {}
    /// Numbers a new job for `key` and returns its number.
    public mutating func start(_ key: String) -> Int {
        let n = (newest[key] ?? 0) + 1
        newest[key] = n
        return n
    }
    /// True when a job newer than `number` was asked for `key`.
    public func isStale(_ key: String, _ number: Int) -> Bool { (newest[key] ?? 0) > number }
}

/// The task cards' comments could not be read, so no verdict is known and no body is written. `card` is nil when
/// Trello could not be reached at all.
public struct SinglePRCommentsError: Error, CustomStringConvertible {
    public var card: String?
    public init(card: String?) { self.card = card }
    public var description: String {
        card.map { coreText("The comments of card %@ could not be read, so the review verdict is not known.", table: "SinglePRSync", $0) }
            ?? coreText("The board could not be reached to read the review verdicts.", table: "SinglePRSync")
    }
}

/// The repo's work runs one at a time, in the order asked; different repos run side by side.
public actor SinglePRSync {
    private var tails: [String: Task<Void, Never>] = [:]
    public init() {}

    public func run<T: Sendable>(repo: String, _ work: @escaping @Sendable () async throws -> T) async throws -> T {
        let before = tails[repo]
        // No await between reading and replacing the tail, so two calls can never both follow the same one.
        let mine = Task<T, Error> {
            await before?.value
            return try await work()
        }
        tails[repo] = Task { _ = try? await mine.value }
        return try await mine.value
    }
}

/// Keeps the single PR's link on success. On failure the saved link stays and the message for `jobProblems` comes back.
public func recordSinglePR(_ d: inout Deliverable, repo: String, result: Result<URL, Error>) -> String? {
    switch result {
    case .success(let url):
        d.singlePRs[repo] = url
        return nil
    case .failure(let error):
        let detail: String = switch error as? SinglePRError {
        case .gh(_, _, let message)?: message
        case .unreadable(_, let output)?: output
        case nil: String(describing: error)
        }
        return coreText("The single PR for %@ could not be opened or updated: %@", table: "SinglePRSync", repo,
                        detail.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}

/// The PR number at the end of a GitHub PR URL.
public func singlePRNumber(_ url: URL) -> Int? { Int(url.lastPathComponent) }

/// The PR is open (its URL is known) but writing its body failed with `cause`.
public enum SinglePRSyncError: Error {
    case bodyNotUpdated(URL, cause: Error)
}

/// A sync result as the steps `recordSinglePR` records: an open PR whose body failed is a success (its link) followed by
/// the failure, so the link is kept and the error still shows.
public func singlePRResults(_ result: Result<URL, Error>) -> [Result<URL, Error>] {
    if case .failure(SinglePRSyncError.bodyNotUpdated(let url, let cause)) = result { return [.success(url), .failure(cause)] }
    return [result]
}

/// The branch the feature's cards were planned on: the first `Base: feature/…` line in their descriptions. The feature
/// may be renamed later, while the cards keep their base.
public func singlePRPlannedBranch(_ descs: [String]) -> String? {
    for desc in descs {
        for line in desc.split(whereSeparator: \.isNewline) {
            if let m = line.firstMatch(of: /^Base:\s*(feature\/\S+)\s*$/) { return String(m.1) }
        }
    }
    return nil
}

/// The whole update of one repo: the PR saved for the repo, or else the one found or opened on `branch`; then its body
/// from the finished tasks. Returns the PR's URL; a failed body update throws `SinglePRSyncError.bodyNotUpdated`.
public func singlePRSyncRepo(_ d: Deliverable, repo: String, branch: String, dispatcher: DispatcherData, titles: [String: String],
                             comments: [String: [TrelloComment]] = [:], runner: any CommandRunner) async throws -> URL {
    let tasks = try await singlePRTasks(for: d, repo: repo, dispatcher: dispatcher, titles: titles, comments: comments, runner: runner)
    let body = singlePRBody(feature: d.feature, branch: branch, tasks: tasks)
    let saved = d.singlePRs[repo].flatMap { url in singlePRNumber(url).map { (url, $0) } }
    let url = try saved?.0 ?? singlePREnsure(repo: repo, branch: branch, feature: d.feature, body: body, runner: runner)
    guard let number = saved?.1 ?? singlePRNumber(url) else { throw SinglePRError.unreadable(command: ["gh", "pr", "create"], output: url.absoluteString) }
    do { try singlePRUpdateBody(repo: repo, number: number, body: body, runner: runner) }
    catch { throw SinglePRSyncError.bodyNotUpdated(url, cause: error) }
    return url
}
