import CherryCore
import Foundation

// CF-412: the release rule for standalone cards. On every board refresh (never on the sample board) the due jobs run one at a
// time, oldest merge first. A `Released:` or `Not released:` line goes on the card and ends the card's attempt; a nil leaves
// the card due for the next refresh. Nothing is stored on disk, so a merge made while the app was closed is picked up after it
// opens.

/// A line that could not be commented yet, kept for the board its job came from.
struct ReleasePendingLine: Equatable {
    var board: String
    var card: String
    var line: String
}

/// The agent's thread for one job: the first prompt starts it, later ones go to the same thread.
@MainActor private final class ReleaseThread {
    var id: String?
    var turn = 0
}

extension AppModel {
    func runDueReleases() {
        guard !sample, releaseWorker == nil, trello.value != nil else { return }
        let board = releaseBoardKey
        let pending = releasePending.filter { $0.board == board }
        let jobs = releaseJobsToRun(tasks: snapshot.releaseCandidates, rules: releaseRules(), comments: comments,
                                    running: releasesInProgress.union(pending.map(\.card)))
        guard !jobs.isEmpty || !pending.isEmpty else { return }
        releasesInProgress.formUnion(jobs.map(\.card))
        releaseWorker = Task { [weak self] in
            await self?.releaseBatch(jobs, pending: pending, board: board)
            self?.releasesInProgress.subtract(jobs.map(\.card))
            self?.releaseWorker = nil
        }
    }

    private func releaseRules() -> ProjectRulesBook {
        ProjectRulesBook.load(url: projectRulesURL(home: FileManager.default.homeDirectoryForCurrentUser))
    }

    private func releaseBatch(_ jobs: [ReleaseJob], pending: [ReleasePendingLine], board: String) async {
        // Lines made earlier whose comment failed: sent again while their board is the one shown.
        for p in pending where releaseBoardKey == board {
            if await postComment(p.card, p.line) { releasePending.removeAll { $0 == p } }
        }
        var checked: [ReleaseJob] = []
        for job in jobs where await commentsSayDue(job, board: board) { checked.append(job) }
        // Oldest merge first, so a newer release never swallows the range of an older one.
        let runner = AppModel.toolRunner
        let ordered = await Task.detached { orderReleaseJobs(checked, runner: runner) }.value
        for job in ordered { await runRelease(job, board: board) }
    }

    /// Done cards' comments are not read with the board, so each card's are read once per board before its first job:
    /// a line already there ends the attempt. A failed read leaves the card for the next refresh.
    private func commentsSayDue(_ job: ReleaseJob, board: String) async -> Bool {
        let key = board + "\n" + job.card
        if !releaseCommentsRead.contains(key) {
            guard let reader = try? await trelloAccess().reader else { return false }
            let r = await Web.load(reader.comments(card: job.card))
            guard r.status == 200, let found = try? decodeComments(r.data), releaseBoardKey == board else { return false }
            keepComments(job.card, found)
            releaseCommentsRead.insert(key)
        }
        return releaseStillDue(job, board: board)
    }

    /// The job is still due on its own board: the card, its comments and the rule as they are now.
    private func releaseStillDue(_ job: ReleaseJob, board: String) -> Bool {
        releaseBoardKey == board
            && releaseJobsToRun(tasks: snapshot.releaseCandidates, rules: releaseRules(), comments: comments, running: []).contains(job)
    }

    private func runRelease(_ job: ReleaseJob, board: String) async {
        let thread = ReleaseThread()
        let line = await runReleaseJob(job, runner: AppModel.toolRunner, ask: { [weak self] prompt in
            guard let self else { throw CancellationError() }
            return try await self.askReleaseAgent(prompt, job: job, thread: thread)
        }, stillDue: { [weak self] in
            await self?.releaseStillDue(job, board: board) ?? false
        })
        if let id = thread.id { settleHelper(id) }
        guard let line else { return } // nothing written: the card stays due for the next refresh
        // The line goes to the board the job came from. If that board is not shown, or the comment fails, it waits.
        if releaseBoardKey == board, await postComment(job.card, line) { return }
        releasePending.append(ReleasePendingLine(board: board, card: job.card, line: line))
    }

    /// Sends one prompt to the release agent and waits for its reply. The error text ends up in a `Not released:` line on the
    /// card, so it stays English (ReleaseRule.txt).
    private func askReleaseAgent(_ prompt: String, job: ReleaseJob, thread: ReleaseThread) async throws -> String {
        guard let helper else { throw Problem(description: "the dispatcher's settings could not be read") }
        guard helper.repos[job.repo] != nil else { throw Problem(description: "the dispatcher has no T3 project for \(job.repo)") }
        guard let node = Node.find(dispatcher: folder) else { throw Problem(description: "the node command was not found") }
        if let id = thread.id {
            thread.turn += 1
            _ = try await node.run(prompt: prompt) { helperSend(helper, thread: id, promptFile: $0) }
            return try await featureAnswer(in: id, turn: thread.turn)
        }
        let said = try await withAppPick(.question, repo: job.repo, project: job.project) { pick in
            try await node.run(prompt: prompt) { helperStart(helper, repo: job.repo, link: job.shortLink, promptFile: $0, pick: pick) ?? [] }
        }
        guard let id = startedThread(said) else { throw Problem(description: "T3 did not name the new thread") }
        thread.id = id; thread.turn = 1
        return try await featureAnswer(in: id, turn: 1)
    }
}
