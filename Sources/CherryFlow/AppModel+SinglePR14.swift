import CherryCore
import Foundation

// CF-277: on every look at the board, a task of a single PR deliverable that reached done opens (or finds) its repo's
// single PR and rewrites the body. One repo at a time through SinglePRSync. The PR is never merged from here: the
// production rollout card does that.

struct SinglePRState {
    let sync = SinglePRSync()
    /// Deliverable id to the done cards whose repo's single PR was written with them. Kept in memory: after a restart the
    /// next look sends them again, which reuses the saved PR and rewrites the same body.
    var seen: [String: Set<String>] = [:]
    /// Deliverable id to the done cards a running job is sending. They count as seen until it ends, then become seen
    /// (success) or not (failure, or the result was dropped).
    var running: [String: Set<String>] = [:]
    /// "deliverable|repo" to the last time `gh` failed there, so a failing repo is tried again after a pause, not every look.
    var failedAt: [String: Date] = [:]
    /// The message each deliverable shows in `jobProblems`, so a later success clears only that one.
    var shown: [String: String] = [:]
}

/// How long a repo whose `gh` call failed waits before the app tries it again.
private let singlePRRetry: TimeInterval = 300

extension AppModel {
    func followSinglePRs() {
        guard onCherry, !sample, let data = files.value, let lists = trello.value else { return }
        let repos = data.cards.compactMapValues(\.repo)
        let titles = Dictionary(boardCards.map { ($0.id, $0.seen.title) }, uniquingKeysWith: { a, _ in a })
        let descs = Dictionary(lists.flatMap(\.cards).map { ($0.id, $0.desc) }, uniquingKeysWith: { a, _ in a })
        let now = Date()
        for d in book.deliverables where d.isSinglePR && d.acceptedAt == nil {
            let done = Set(d.cards.keys.filter { data.cards[$0]?.phase == .done })
            let handled = (singlePR14.seen[d.id] ?? []).union(singlePR14.running[d.id] ?? [])
            let actions = singlePRStep(for: d, doneCards: done, seen: handled, repos: repos)
            let wanted = Set(actions.map { action in switch action { case .ensure(let r), .updateBody(let r): r } })
            // A repo that failed a moment ago waits; its cards stay unseen, so it is tried again after the pause.
            let due = wanted.filter { r in singlePR14.failedAt[key(d.id, r)].map { now.timeIntervalSince($0) >= singlePRRetry } ?? true }
            // The planned branch from the cards' Base line; the feature's name only when no card has one yet.
            let branch = singlePRPlannedBranch(d.cardOrder.compactMap { descs[$0] }) ?? featureBranch(d.feature)
            for repo in due.sorted() {
                let cards = done.filter { repos[$0] == repo }
                singlePR14.running[d.id, default: []].formUnion(cards)
                syncSinglePR(d, repo: repo, branch: branch, cards: cards, dispatcher: data, titles: titles)
            }
        }
    }

    /// The single PR's failure for this deliverable, shown beside its single PR links.
    func singlePRProblem(_ id: String) -> String? {
        guard let shown = singlePR14.shown[id], jobProblems[id] == shown else { return nil }
        return shown
    }

    /// What a helper could not do, without the single PR's failure, which has its own line.
    func helperProblem(_ id: String) -> String? { singlePRProblem(id) == nil ? jobProblems[id] : nil }

    private func key(_ id: String, _ repo: String) -> String { "\(id)|\(repo)" }

    private func syncSinglePR(_ d: Deliverable, repo: String, branch: String, cards: Set<String>, dispatcher: DispatcherData, titles: [String: String]) {
        let id = d.id, sync = singlePR14.sync, comments = comments.filter { cards.contains($0.key) }
        Task {
            let result: Result<URL, Error>
            do {
                result = .success(try await sync.run(repo: repo) {
                    try await singlePRSyncRepo(d, repo: repo, branch: branch, dispatcher: dispatcher, titles: titles,
                                               comments: comments, runner: AppModel.toolRunner)
                })
            } catch { result = .failure(error) }
            singlePR14.running[id]?.subtract(cards)
            // The board changed while gh ran: this deliverable is not in the open book now. Nothing is marked seen,
            // so the cards are sent again when it comes back.
            guard book.deliverables.contains(where: { $0.id == id }) else { return }
            var message: String?
            edit { $0.change(id) { message = recordSinglePR(&$0, repo: repo, result: result) } }
            if let message {
                jobProblems[id] = message
                singlePR14.shown[id] = message
                singlePR14.failedAt[key(id, repo)] = Date()
            } else {
                singlePR14.seen[id, default: []].formUnion(cards)
                singlePR14.failedAt[key(id, repo)] = nil
                if singlePRProblem(id) != nil, !singlePR14.failedAt.keys.contains(where: { $0.hasPrefix("\(id)|") }) {
                    jobProblems[id] = nil; singlePR14.shown[id] = nil
                }
            }
        }
    }
}
