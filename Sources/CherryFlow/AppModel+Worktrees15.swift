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
              let lists = boardLists.value, boardLists.problem == nil, let read = boardLists.lastGood, now.timeIntervalSince(read) < freshBoard,
              let data = files.value, files.problem == nil, let helper, let board = lastBoardCanonicalID else { return }
        let cards = lists.flatMap { l in l.cards.map { WorktreeCard(card: $0.id, list: ListKind(listName: l.name), state: data.cards[$0.id]) } }
        let waiting = Set(worktrees15.failedAt.filter { now.timeIntervalSince($0.value) < worktreeRetry }.keys)
        let jobs = worktreeJobs(cards, clones: helper.repos.compactMapValues(\.folder), skip: worktrees15.finished.union(waiting))
        worktrees15.lastRun = now
        guard !jobs.isEmpty else { return }
        worktrees15.busy = true
        let from = folder, fromStore = store
        Task {
            // Right before each removal the card is read again on the same board and store; a failed read, an archived card,
            // one no longer in Done or one on another board (compared by the id the board read gave, not config.json's) defers it.
            guard let reader = try? await boardAccess().reader, folder == from, store == fromStore else { worktrees15.busy = false; return }
            let confirm: @Sendable (String) async -> Bool = { card in
                let read = await Web.load(reader.card(card), store: fromStore)
                return cardStillDone(status: read.status, data: read.data, board: board)
            }
            var results: [(WorktreeJob, WorktreeCleanup)] = []
            for job in jobs {
                let result = await Task.detached(priority: .utility) {
                    await removeCardWorktree(clone: job.clone, card: job.folderId, pr: job.pr, runner: ProcessRunner()) { await confirm(job.card) }
                }.value
                results.append((job, result))
            }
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
