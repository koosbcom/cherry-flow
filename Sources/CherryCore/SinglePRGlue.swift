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

/// What to do now: for every repo where a task of `d` reached done since `seen`, an `.ensure` and an `.updateBody`, repos
/// in name order. `repos` gives each card's `owner/name` (the dispatcher's `CardState.repo`). Empty with the mode off, so
/// a repo with no finished task gets no PR.
public func singlePRStep(for d: Deliverable, doneCards: Set<String>, seen: Set<String>, repos: [String: String]) -> [SinglePRAction] {
    guard d.isSinglePR else { return [] }
    let stages = stageCards(d)
    let fresh = doneCards.subtracting(seen).filter { d.cards[$0] != nil && !stages.contains($0) }
    let touched = Set(fresh.compactMap { repos[$0] }.filter { !$0.isEmpty })
    return touched.sorted().flatMap { [SinglePRAction.ensure(repo: $0), .updateBody(repo: $0)] }
}

/// The review verdict of a finished task, from its ledger. Goes to the PR body on GitHub, so it stays English.
func singlePRVerdict(_ state: CardState) -> String? {
    guard state.verifier != nil || state.reviews != nil || !state.ledger.isEmpty else { return nil }
    var parts = ["approve"]
    let fixed = state.ledger.filter { $0.status == "fixed" }.count, open = state.ledger.filter(\.isOpen).count
    if fixed > 0 { parts.append(fixed == 1 ? "1 finding fixed" : "\(fixed) findings fixed") }
    if open > 0 { parts.append(open == 1 ? "1 finding left open" : "\(open) findings left open") }
    return parts.joined(separator: ", ")
}

/// The finished tasks of `d` in `repo`, in the order they finished, each with its own PR's commits and its review. Stage
/// cards, other repos' tasks and unfinished ones are left out. `titles` (card id to title) wins over the deliverable's.
public func singlePRTasks(for d: Deliverable, repo: String, dispatcher: DispatcherData, titles: [String: String],
                          runner: any CommandRunner) async throws -> [SinglePRTask] {
    let stages = stageCards(d)
    let done = d.cards.keys.compactMap { id -> (String, CardState)? in
        guard !stages.contains(id), let s = dispatcher.cards[id], s.phase == .done, s.repo == repo else { return nil }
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
    return try done.map { id, s in
        let number = s.pr.flatMap { Int($0.lastPathComponent) }
        let commits = try number.map { try singlePRTaskCommits(repo: repo, pr: $0, runner: runner) } ?? []
        return SinglePRTask(card: id, title: titles[id] ?? d.cards[id]?.title ?? id, pr: s.pr, commits: commits,
                            reviews: s.reviews, verdict: singlePRVerdict(s))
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

/// The whole update of one repo: open or find the PR, then write the body from the finished tasks. Returns the PR's URL.
public func singlePRSyncRepo(_ d: Deliverable, repo: String, dispatcher: DispatcherData, titles: [String: String],
                             runner: any CommandRunner) async throws -> URL {
    let branch = featureBranch(d.feature)
    let tasks = try await singlePRTasks(for: d, repo: repo, dispatcher: dispatcher, titles: titles, runner: runner)
    let body = singlePRBody(feature: d.feature, branch: branch, tasks: tasks)
    let url = try singlePREnsure(repo: repo, branch: branch, feature: d.feature, body: body, runner: runner)
    guard let number = singlePRNumber(url) else { throw SinglePRError.unreadable(command: ["gh", "pr", "create"], output: url.absoluteString) }
    try singlePRUpdateBody(repo: repo, number: number, body: body, runner: runner)
    return url
}
