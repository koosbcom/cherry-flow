import CherryCore
import Foundation

// CF-277: on every look at the board, a task of a single PR deliverable that reached done opens (or finds) its repo's
// single PR and rewrites the body. One repo at a time through SinglePRSync. The PR is never merged from here: the
// production rollout card does that.

struct SinglePRState {
    let sync = SinglePRSync()
    /// Deliverable id to the done cards already sent to their repo's single PR. Kept in memory: after a restart the next
    /// look sends them again, which finds the open PR and rewrites the same body.
    var seen: [String: Set<String>] = [:]
    /// "deliverable|repo" to the last time `gh` failed there, so a failing repo is tried again after a pause, not every look.
    var failedAt: [String: Date] = [:]
    /// The message each deliverable shows in `jobProblems`, so a later success clears only that one.
    var shown: [String: String] = [:]
}

/// How long a repo whose `gh` call failed waits before the app tries it again.
private let singlePRRetry: TimeInterval = 300

extension AppModel {
    func followSinglePRs() {
        guard onCherry, !sample, let data = files.value else { return }
        let repos = data.cards.compactMapValues(\.repo)
        let titles = Dictionary(boardCards.map { ($0.id, $0.seen.title) }, uniquingKeysWith: { a, _ in a })
        let now = Date()
        for d in book.deliverables where d.isSinglePR && d.acceptedAt == nil {
            let done = Set(d.cards.keys.filter { data.cards[$0]?.phase == .done })
            let seen = singlePR14.seen[d.id] ?? []
            let actions = singlePRStep(for: d, doneCards: done, seen: seen, repos: repos)
            let wanted = Set(actions.map { action in switch action { case .ensure(let r), .updateBody(let r): r } })
            let paused = wanted.filter { r in singlePR14.failedAt[key(d.id, r)].map { now.timeIntervalSince($0) < singlePRRetry } ?? false }
            // Cards of a paused repo stay unseen, so the repo is tried again once the pause is over.
            singlePR14.seen[d.id] = seen.union(done.filter { repos[$0].map { !paused.contains($0) } ?? true })
            for repo in wanted.subtracting(paused).sorted() { syncSinglePR(d, repo: repo, dispatcher: data, titles: titles) }
        }
    }

    private func key(_ id: String, _ repo: String) -> String { "\(id)|\(repo)" }

    private func syncSinglePR(_ d: Deliverable, repo: String, dispatcher: DispatcherData, titles: [String: String]) {
        let id = d.id, sync = singlePR14.sync
        Task {
            let result: Result<URL, Error>
            do {
                result = .success(try await sync.run(repo: repo) {
                    try await singlePRSyncRepo(d, repo: repo, dispatcher: dispatcher, titles: titles, runner: ProcessRunner())
                })
            } catch { result = .failure(error) }
            // The board changed while gh ran: this deliverable is not in the open book any more.
            guard book.deliverables.contains(where: { $0.id == id }) else { return }
            var message: String?
            edit { $0.change(id) { message = recordSinglePR(&$0, repo: repo, result: result) } }
            if let message {
                jobProblems[id] = message
                singlePR14.shown[id] = message
                singlePR14.failedAt[key(id, repo)] = Date()
                let ofRepo = Set(d.cards.keys.filter { dispatcher.cards[$0]?.repo == repo })
                singlePR14.seen[id]?.subtract(ofRepo)
            } else {
                singlePR14.failedAt[key(id, repo)] = nil
                if let shown = singlePR14.shown[id], jobProblems[id] == shown, !singlePR14.failedAt.keys.contains(where: { $0.hasPrefix("\(id)|") }) {
                    jobProblems[id] = nil; singlePR14.shown[id] = nil
                }
            }
        }
    }
}
