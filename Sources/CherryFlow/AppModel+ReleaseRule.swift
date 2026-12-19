import CherryCore
import Foundation

// CF-412: the release rule for standalone cards. On every board refresh (never on the sample board) the due jobs run one at a
// time, oldest merge first. A `Released:` or `Not released:` line goes on the card and ends the card's attempt; a nil leaves
// the card due for the next refresh. Nothing is stored on disk, so a merge made while the app was closed is picked up after it
// opens.
// CF-414: a delivery whose prod stage card is in Done adds one job per merged repo to the same queue, once the prod card's
// comments were read; each line goes to the prod card.
// CF-467: after the card jobs, every PR merged into a project's repo since release was turned on is released by the local `gh`,
// one at a time, a second apart; each outcome goes into release-merges.json instead of a card. Card jobs write there too.

/// A line that could not be commented yet, kept for the board its job came from.
struct ReleasePendingLine: Equatable {
    var board: String
    var card: String
    var repo: String
    var line: String
}

/// The board a batch works on, with the Trello access and store read for it: every read and comment of the batch uses
/// these, never whatever board is current when the request goes out.
private struct ReleaseOrigin {
    let board: String
    let reader: TrelloReader
    let writer: TrelloWriter
    let store: CardStore
}

/// What a card's comments say before its job runs.
private enum ReleaseComments { case due, answered, unread }

/// The agent's thread for one job: the first prompt starts it, later ones go to the same thread.
@MainActor private final class ReleaseThread {
    var id: String?
    var turn = 0
}

extension AppModel {
    func runDueReleases() {
        guard !sample, releaseWorker == nil else { return }
        let board = releaseBoardKey
        let pending = trello.value == nil ? [] : releasePending.filter { $0.board == board }
        let jobs = trello.value == nil ? [] : jobsToStart(board: board, pending: pending)
        let unread = trello.value == nil ? [] : deliveryCardsToRead(board: board)
        let cards = !jobs.isEmpty || !pending.isEmpty || !unread.isEmpty
        let scan = mergeReleaseScanDue()
        guard cards || scan else { return }
        if scan { mergeReleaseScanAt = Date() }
        releasesInProgress.formUnion(jobs.map(\.key))
        releaseWorker = Task { [weak self] in
            if cards {
                let more = await self?.releaseBatch(jobs, pending: pending, board: board, unread: unread) ?? []
                self?.releasesInProgress.subtract(jobs.map(\.key) + more)
            }
            if scan { await self?.runMergeReleases() }
            self?.releaseWorker = nil
        }
    }

    // MARK: Merge releases (CF-467)

    /// How often the merges are read: each read asks GitHub for every repo's PRs and recent releases.
    private static let mergeReleaseScanEvery: TimeInterval = 300

    /// A project has release on and the merges were not read in the last few minutes.
    private func mergeReleaseScanDue() -> Bool {
        if let at = mergeReleaseScanAt, Date().timeIntervalSince(at) < Self.mergeReleaseScanEvery { return false }
        return releaseRules().rules.values.contains { ruleActive($0) != nil }
    }

    /// The repos of each project with release on, with the base its Add repo row names (else GitHub's default branch).
    private func mergeReleaseRepos(_ rules: ProjectRulesBook) -> [String: [ReleaseRepo]] {
        var out: [String: [ReleaseRepo]] = [:]
        for project in rules.rules.keys where ruleActive(rules[project]) != nil {
            let added = step9ByProject.first { sameName($0.key, project) }?.value.added?.repos ?? [:]
            let repos = projectRepos(project).map { r in
                ReleaseRepo(repo: r.repo, base: added.first { $0.key.lowercased() == r.repo.lowercased() }?.value.baseBranch)
            }
            if !repos.isEmpty { out[project] = repos }
        }
        return out
    }

    /// Reads the due merges and publishes them one at a time, oldest first, a second apart. A job that ends without an outcome
    /// stops the later jobs of its repo until the next read, so a newer release never takes an older merge's commits.
    private func runMergeReleases() async {
        let rules = releaseRules()
        let repos = mergeReleaseRepos(rules)
        guard !repos.isEmpty else { return }
        let url = releaseMergesURL(home: FileManager.default.homeDirectoryForCurrentUser)
        let runner = AppModel.toolRunner
        let jobs = await Task.detached { () -> [MergeReleaseJob] in
            var ledger = ReleaseMergeLedger.load(url: url)
            let before = ledger.entries
            let jobs = dueMergeReleases(rules: rules, repos: repos, ledger: &ledger, runner: runner)
            let found = ledger.entries.filter { before[$0.key] == nil }
            if !found.isEmpty {
                ReleaseMergeLedger.update(url: url) { l in for (k, v) in found where l.entries[k] == nil { l.entries[k] = v } }
            }
            return jobs
        }.value
        var blocked: Set<String> = []
        var created = false
        for job in jobs where !blocked.contains(job.repo.lowercased()) {
            guard !sample, mergeReleaseStillDue(job) else { continue }
            var ledger = ReleaseMergeLedger.load(url: url)
            guard ledger.value(repo: job.repo, sha: job.mergeSha) == nil else { continue }
            if created { try? await Task.sleep(nanoseconds: UInt64(mergeReleaseGap * 1_000_000_000)) }
            created = true
            let thread = ReleaseThread()
            let value = await publishMergeRelease(job: job, isNewest: mergeReleaseIsNewest(job, in: jobs), runner: runner, ask: { [weak self] prompt in
                guard let self else { throw CancellationError() }
                return try await self.askReleaseAgent(prompt, repo: job.repo, project: job.project, link: "\(job.repo)#\(job.number)", thread: thread)
            }, stillDue: { [weak self] in
                await self?.mergeReleaseStillDue(job) ?? false
            }, ledger: &ledger)
            if let id = thread.id { settleHelper(id) }
            if let value {
                ReleaseMergeLedger.update(url: url) { $0.record(repo: job.repo, sha: job.mergeSha, value: value) }
            } else {
                blocked.insert(job.repo.lowercased())
            }
        }
    }

    /// The job's project still has release on, since the same date.
    private func mergeReleaseStillDue(_ job: MergeReleaseJob) -> Bool {
        ruleActive(releaseRules()[job.project]) == job.releaseSince
    }

    /// CF-414: the `Released:` and `Not released:` lines on the delivery's prod stage card, one row per repo.
    func deliveryReleases(_ d: Deliverable) -> [DeliveryReleaseRow] {
        guard let card = deliveryProdStage(d)?.card else { return [] }
        return deliveryReleaseRows(comments: cardTexts(card))
    }

    private func releaseKey(_ job: ReleaseJob) -> String { "\(job.key)\n\(job.releaseSince.timeIntervalSinceReferenceDate)" }

    /// Every due job, standalone cards and deliveries, that is not running, waiting to comment or known to be too old.
    private func jobsToStart(board: String, pending: [ReleasePendingLine]) -> [ReleaseJob] {
        let running = releasesInProgress.union(pending.map { releaseJobKey(card: $0.card, repo: $0.repo) })
        return dueReleaseJobs(board: board).filter { !running.contains($0.key) && !releaseMergedBefore.contains(releaseKey($0)) }
    }

    /// Standalone jobs, then each delivery's jobs whose prod card's comments were read on this board.
    private func dueReleaseJobs(board: String) -> [ReleaseJob] {
        let rules = releaseRules(), tasks = snapshot.releaseCandidates
        let standalone = releaseJobsToRun(tasks: tasks, rules: rules, comments: comments, running: [])
        let deliveries = book.deliverables.flatMap { d -> [ReleaseJob] in
            guard let card = deliveryProdStage(d)?.card, releaseCommentsRead.contains(board + "\n" + card) else { return [] }
            return dueDeliveryReleases(deliverable: d, tasks: tasks, comments: comments, rules: rules)
        }
        return standalone + deliveries
    }

    /// Prod stage cards in Done, or archived after their stage passed, whose comments were not read on this board yet. Read
    /// whether or not release is on, so the Deliverables screen still shows the release lines already on the card.
    private func deliveryCardsToRead(board: String) -> [String] {
        let done = Set(snapshot.releaseCandidates.filter { $0.list == .done && $0.stage == .prod }.map(\.id))
        let onBoard = Set(snapshot.tasks.map(\.id) + snapshot.releaseCandidates.map(\.id))
        return deliveryReleaseCards(book.deliverables, doneProd: done, onBoard: onBoard)
            .filter { !releaseCommentsRead.contains(board + "\n" + $0) }
    }

    private func releaseRules() -> ProjectRulesBook {
        ProjectRulesBook.load(url: projectRulesURL(home: FileManager.default.homeDirectoryForCurrentUser))
    }

    /// Returns the keys of the delivery jobs it added to `releasesInProgress`.
    private func releaseBatch(_ jobs: [ReleaseJob], pending: [ReleasePendingLine], board: String, unread: [String]) async -> [String] {
        let storeNow = store
        guard let access = try? await trelloAccess(), releaseBoardKey == board, store == storeNow else { return [] }
        let origin = ReleaseOrigin(board: board, reader: access.reader, writer: access.writer, store: storeNow)

        // Lines made earlier whose comment failed. The comment may have been saved with its answer lost, so the card is read
        // first and the line is dropped if it is already there.
        for p in pending {
            switch await releaseComments(card: p.card, repo: p.repo, origin: origin, fresh: true) {
            case .answered: releasePending.removeAll { $0 == p }
            case .due: if await releasePost(p.card, p.line, origin: origin) { releasePending.removeAll { $0 == p } }
            case .unread: continue
            }
        }

        // A delivery's prod card in Done: its comments say which repos merged (`Merged:`) and which were answered already.
        for card in unread {
            _ = await releaseComments(card: card, repo: "", origin: origin, fresh: false)
        }
        guard releaseBoardKey == board else { return [] }
        let more = jobsToStart(board: board, pending: releasePending.filter { $0.board == board })
            .filter { job in !jobs.contains { $0.key == job.key } }
        releasesInProgress.formUnion(more.map(\.key))
        let all = jobs + more

        // Oldest merge first, so a newer release never takes the commits of an older merge. A repo whose order is not
        // known (a PR or a card's comments could not be read, or a job had to wait) runs nothing more in this batch.
        let runner = AppModel.toolRunner
        let order = await Task.detached { orderReleaseJobs(all, runner: runner) }.value
        releaseMergedBefore.formUnion(order.mergedBefore.map(releaseKey))
        var blocked = order.deferredRepos
        for job in order.run where !blocked.contains(job.repo.lowercased()) {
            guard releaseBoardKey == board else { return more.map(\.key) }
            switch await releaseComments(card: job.card, repo: job.repo, origin: origin, fresh: false) {
            case .answered: continue
            case .unread: blocked.insert(job.repo.lowercased()); continue
            case .due: break
            }
            guard releaseStillDue(job, board: board) else { continue }
            if await runRelease(job, origin: origin) == nil { blocked.insert(job.repo.lowercased()) }
        }
        return more.map(\.key)
    }

    /// Done cards' comments are not read with the board, so each card's are read once per board before its first job
    /// (`fresh` reads them again).
    private func releaseComments(card: String, repo: String, origin: ReleaseOrigin, fresh: Bool) async -> ReleaseComments {
        let key = origin.board + "\n" + card
        if fresh || !releaseCommentsRead.contains(key) {
            let r = await Web.load(origin.reader.comments(card: card), store: origin.store)
            guard r.status == 200, let found = try? decodeComments(r.data), releaseBoardKey == origin.board else { return .unread }
            keepComments(card, found)
            releaseCommentsRead.insert(key)
        }
        return hasReleaseLine(comments[card] ?? [], repo: repo) ? .answered : .due
    }

    /// The job is still due on its own board: the card, its comments and the rule as they are now.
    private func releaseStillDue(_ job: ReleaseJob, board: String) -> Bool {
        releaseBoardKey == board && dueReleaseJobs(board: board).contains(job)
    }

    /// Runs the job and comments its line; returns the line, or nil when the job had nothing to do yet.
    private func runRelease(_ job: ReleaseJob, origin: ReleaseOrigin) async -> String? {
        let thread = ReleaseThread()
        let line = await runReleaseJob(job, runner: AppModel.toolRunner, ask: { [weak self] prompt in
            guard let self else { throw CancellationError() }
            return try await self.askReleaseAgent(prompt, repo: job.repo, project: job.project, link: job.shortLink, thread: thread)
        }, stillDue: { [weak self] in
            await self?.releaseStillDue(job, board: origin.board) ?? false
        }, ledgerURL: releaseMergesURL(home: FileManager.default.homeDirectoryForCurrentUser))
        if let id = thread.id { settleHelper(id) }
        guard let line else { return nil } // nothing written: the card stays due for the next refresh
        // The line goes to the board the job came from; if that fails it waits and is sent again on a later refresh.
        if await !releasePost(job.card, line, origin: origin) {
            releasePending.append(ReleasePendingLine(board: origin.board, card: job.card, repo: job.repo, line: line))
        }
        return line
    }

    /// Comments `line` on the card through the origin's writer and store. False when it was not sent.
    private func releasePost(_ card: String, _ line: String, origin: ReleaseOrigin) async -> Bool {
        guard releaseBoardKey == origin.board else { return false }
        let r = await Web.load(origin.writer.comment(card: card, text: line), store: origin.store)
        guard r.status == 200 else { return false }
        if releaseBoardKey == origin.board { noteSentComment(card, TrelloComment(at: Date(), text: line)) }
        return true
    }

    /// Sends one prompt to the release agent and waits for its reply. The error text ends up in a `Not released:` line on the
    /// card, so it stays English (ReleaseRule.txt).
    private func askReleaseAgent(_ prompt: String, repo: String, project: String, link: String, thread: ReleaseThread) async throws -> String {
        guard let helper else { throw Problem(description: "the dispatcher's settings could not be read") }
        guard helper.repos[repo] != nil else { throw Problem(description: "the dispatcher has no T3 project for \(repo)") }
        guard let node = Node.find(dispatcher: folder) else { throw Problem(description: "the node command was not found") }
        if let id = thread.id {
            thread.turn += 1
            _ = try await node.run(prompt: prompt) { helperSend(helper, thread: id, promptFile: $0) }
            return try await featureAnswer(in: id, turn: thread.turn)
        }
        let said = try await withAppPick(.question, repo: repo, project: project) { pick in
            try await node.run(prompt: prompt) { helperStart(helper, repo: repo, link: link, promptFile: $0, pick: pick) ?? [] }
        }
        guard let id = startedThread(said) else { throw Problem(description: "T3 did not name the new thread") }
        thread.id = id; thread.turn = 1
        return try await featureAnswer(in: id, turn: 1)
    }
}
