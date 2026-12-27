import CherryCore
import Foundation

// CF-474: on every board refresh, each open card with a PR, of a project with lint on and a repo whose lint runs in CI, has its
// PR head and checks read with one `gh pr view`, one card at a time. When the head or the verdict changed since the repo's
// latest `Lint:` line, a new line goes on the card through the release rule's writer; CherryAgent's gate reads it.
// Only on Cherry Flow's own store, never on the sample board. The lines are machine-read, so they stay English (LintGate.txt).

/// The one read run in progress. AppModel lives on the main actor, so this does too.
@MainActor private var lintReadWorker: Task<Void, Never>?

extension AppModel {
    /// Starts a run over the due cards, unless one is going or none is due.
    func runDueLintReads() {
        guard !sample, case .cherry = store, lintReadWorker == nil, boardLists.value != nil else { return }
        let home = FileManager.default.homeDirectoryForCurrentUser
        let rules = ProjectRulesBook.load(url: projectRulesURL(home: home))
        guard rules.rules.values.contains(where: \.lint) else { return }
        let jobs = lintReadJobs(tasks: snapshot.tasks, rules: rules, book: LintBook.load(url: lintBookURL(home: home)))
        guard !jobs.isEmpty else { return }
        let board = releaseBoardKey
        lintReadWorker = Task { [weak self] in
            await self?.runLintReads(jobs, board: board)
            lintReadWorker = nil
        }
    }

    private func runLintReads(_ jobs: [LintReadJob], board: String) async {
        let storeNow = store
        guard let access = try? await boardAccess() else { return }
        let runner = AppModel.toolRunner
        for job in jobs {
            guard releaseBoardKey == board, store == storeNow, !sample else { return }
            // The card's comments as they are now, so a line written elsewhere since the last refresh is not written again.
            let read = await Web.load(access.reader.comments(card: job.card), store: storeNow)
            guard read.status == 200, let said = try? decodeComments(read.data), releaseBoardKey == board else { continue }
            keepComments(job.card, said)
            guard let line = await Task.detached(operation: { lintReadLine(job: job, comments: said, runner: runner) }).value,
                  releaseBoardKey == board, store == storeNow else { continue }
            let sent = await Web.load(access.writer.comment(card: job.card, text: line), store: storeNow)
            if sent.status == 200, releaseBoardKey == board { noteSentComment(job.card, CardComment(at: Date(), text: line)) }
        }
    }
}
