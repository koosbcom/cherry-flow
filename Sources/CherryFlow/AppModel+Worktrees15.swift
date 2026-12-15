import CherryCore
import Foundation

// CF-288: a card the dispatcher merged and moved to Done loses its builder worktree (`<clone>-dsp-<card>`). A card counts as
// finished only once its try ends for good; a failure (git, gh, an open PR, a note not sent) is tried again after a pause.
// A worktree with uncommitted changes keeps its folder and gets one note on the card, ever.

struct WorktreeCleanupState {
    /// Board card ids finished since launch.
    var finished: Set<String> = []
    /// Card id to the time its last try failed, so it waits before the next.
    var failedAt: [String: Date] = [:]
    var busy = false
    var lastRun = Date.distantPast
}

/// UserDefaults key: the cards that already got the "worktree kept" note, so a restart does not post it again.
private let notedKey = "worktreeKeptNoted"
/// How long a failed card waits before it is tried again.
private let worktreeRetry: TimeInterval = 300
/// The board read the cleanup trusts: a newer one than this, without a problem.
private let freshBoard: TimeInterval = 300

extension AppModel {
    func cleanWorktrees() {
        let now = Date()
        // Only a fresh, complete read of the same board the dispatcher works on: a failed read keeps the last lists, and a
        // card that left Done since must not be cleaned from them.
        guard !sample, !worktrees15.busy, now.timeIntervalSince(worktrees15.lastRun) >= 60, canEditDeliverables,
              let lists = trello.value, trello.problem == nil, let read = trello.lastGood, now.timeIntervalSince(read) < freshBoard,
              let data = files.value, files.problem == nil, let helper else { return }
        let cards = lists.flatMap { l in l.cards.map { WorktreeCard(card: $0.id, list: ListKind(listName: l.name), state: data.cards[$0.id]) } }
        let waiting = Set(worktrees15.failedAt.filter { now.timeIntervalSince($0.value) < worktreeRetry }.keys)
        let jobs = worktreeJobs(cards, clones: helper.repos.compactMapValues(\.folder), skip: worktrees15.finished.union(waiting))
        worktrees15.lastRun = now
        guard !jobs.isEmpty else { return }
        worktrees15.busy = true
        Task {
            let results = await Task.detached(priority: .utility) {
                jobs.map { ($0, removeCardWorktree(clone: $0.clone, card: $0.folderId, pr: $0.pr, runner: ProcessRunner())) }
            }.value
            var noted = Set(UserDefaults.standard.stringArray(forKey: notedKey) ?? [])
            for (job, result) in results {
                var done = false
                switch worktreeNext(result) {
                case .finished: done = true
                case .retry: done = false
                case .note(let text):
                    if noted.contains(job.card) { done = true }
                    else if await postComment(job.card, text) { noted.insert(job.card); done = true }
                }
                if done { worktrees15.finished.insert(job.card); worktrees15.failedAt[job.card] = nil }
                else { worktrees15.failedAt[job.card] = Date() }
            }
            UserDefaults.standard.set(noted.sorted(), forKey: notedKey)
            worktrees15.busy = false
        }
    }
}
