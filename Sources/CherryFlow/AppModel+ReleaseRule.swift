import CherryCore
import Foundation

// CF-412: the release rule for standalone cards. On every board refresh (never on the sample board) the due jobs run one at a
// time. A `Released:` or `Not released:` line goes on the card and ends the card's attempt; a nil leaves the card due for a
// later refresh. Nothing is stored on disk, so a merge made while the app was closed is picked up after it opens.

/// The agent's thread for one job: the first prompt starts it, the retry goes to the same thread.
@MainActor private final class ReleaseThread {
    var id: String?
    var turn = 0
}

extension AppModel {
    /// How long a job that had nothing to do yet waits before it runs again.
    private static let releaseRetryGap: TimeInterval = 60

    func runDueReleases() {
        guard !sample, releaseWorker == nil, trello.value != nil else { return }
        let book = ProjectRulesBook.load(url: projectRulesURL(home: FileManager.default.homeDirectoryForCurrentUser))
        let now = Date()
        let due = dueStandaloneReleases(tasks: snapshot.tasks, rules: book, comments: comments)
            .filter { !releasesInProgress.contains($0.card) && now >= releaseRetryAt[$0.card] ?? .distantPast }
        guard !due.isEmpty else { return }
        releasesInProgress.formUnion(due.map(\.card))
        releaseWorker = Task { [weak self] in
            for job in due {
                await self?.runRelease(job)
                self?.releasesInProgress.remove(job.card)
            }
            self?.releaseWorker = nil
        }
    }

    private func runRelease(_ job: ReleaseJob) async {
        // Done cards' comments are not read with the board, so read them now: a line already there ends the attempt.
        guard let reader = try? await trelloAccess().reader else { releaseRetryAt[job.card] = Date().addingTimeInterval(Self.releaseRetryGap); return }
        let r = await Web.load(reader.comments(card: job.card))
        guard r.status == 200, let found = try? decodeComments(r.data) else {
            releaseRetryAt[job.card] = Date().addingTimeInterval(Self.releaseRetryGap); return
        }
        keepComments(job.card, found)
        let book = ProjectRulesBook.load(url: projectRulesURL(home: FileManager.default.homeDirectoryForCurrentUser))
        let task = snapshot.tasks.filter { $0.id == job.card }
        guard dueStandaloneReleases(tasks: task, rules: book, comments: [job.card: found]) == [job] else { return }

        let thread = ReleaseThread()
        let line = await runReleaseJob(job, runner: AppModel.toolRunner, ask: { [weak self] prompt in
            guard let self else { throw CancellationError() }
            return try await self.askReleaseAgent(prompt, job: job, thread: thread)
        })
        if let id = thread.id { settleHelper(id) }
        guard let line else { releaseRetryAt[job.card] = Date().addingTimeInterval(Self.releaseRetryGap); return }
        releaseRetryAt[job.card] = nil
        // A comment that fails to send leaves the card due; the next run finds the release on the merge and does not make another.
        if !(await postComment(job.card, line)) { releaseRetryAt[job.card] = Date().addingTimeInterval(Self.releaseRetryGap) }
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
