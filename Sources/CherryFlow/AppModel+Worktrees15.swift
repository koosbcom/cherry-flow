import CherryCore
import Foundation

// CF-288: a card the dispatcher merged and moved to Done loses its builder worktree (`<clone>-dsp-<card>`). Each card is tried
// once per launch; one with uncommitted changes keeps its folder and gets one note on the card, ever.

struct WorktreeCleanupState {
    /// Board card ids already tried since launch.
    var handled: Set<String> = []
    var busy = false
    var lastRun = Date.distantPast
}

/// UserDefaults key: the cards that already got the "worktree kept" note, so a restart does not post it again.
private let notedKey = "worktreeKeptNoted"

extension AppModel {
    func cleanWorktrees() {
        guard !sample, !worktrees15.busy, Date().timeIntervalSince(worktrees15.lastRun) >= 60,
              let lists = trello.value, let data = files.value, files.problem == nil, let helper else { return }
        let cards = lists.flatMap { l in l.cards.map { WorktreeCard(card: $0.id, list: ListKind(listName: l.name), state: data.cards[$0.id]) } }
        let clones = helper.repos.compactMapValues(\.folder)
        let jobs = worktreeJobs(cards, clones: clones, handled: worktrees15.handled)
        worktrees15.lastRun = Date()
        guard !jobs.isEmpty else { return }
        worktrees15.busy = true
        worktrees15.handled.formUnion(jobs.map(\.card))
        Task {
            let results = await Task.detached(priority: .utility) {
                jobs.map { ($0, removeCardWorktree(clone: $0.clone, card: $0.folderId, runner: ProcessRunner())) }
            }.value
            var noted = Set(UserDefaults.standard.stringArray(forKey: notedKey) ?? [])
            for (job, result) in results {
                guard case .uncommitted(let path, let changed) = result, !noted.contains(job.card) else { continue }
                if await postComment(job.card, worktreeKeptNote(path: path, files: changed)) { noted.insert(job.card) }
            }
            UserDefaults.standard.set(noted.sorted(), forKey: notedKey)
            worktrees15.busy = false
        }
    }
}
