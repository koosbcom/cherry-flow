import CherryCore
import Foundation

// CF-494: checks open approvals' PR mergeability on refresh, withholds unverified approvals until confirmed MERGEABLE,
// automatically returns conflicting PRs to the builder (once per PR+head) using the same per-card `sending` lock as
// manual send-backs and deliveries, and escalates unresolved conflicts with every conflicting file and each side's intent.

extension AppModel {
    /// Checks open approvals' PR mergeability and sends conflicting PRs back to the builder automatically (once per PR+head).
    func checkApprovalConflicts(_ data: DispatcherData, _ now: Date) {
        let board = "\(store)"
        let jobs = conflictCheckJobs(
            decisions: snapshot.decisions,
            cards: data.cards,
            ledger: sendBack15.ledger,
            verified: sendBack15.verifiedApprovals,
            sending: sendBack15.sending,
            board: board)
        for job in jobs where (sendBack15.conflictCheckedAt[job.card].map { now >= $0 } ?? true)
            && !sendBackBlocked(job.card, delivering: deliveringHere, delivered: deliveryHolds) {
            Task { await checkApprovalConflict(job) }
        }
    }

    private func checkApprovalConflict(_ job: ConflictCheckJob) async {
        let id = job.card
        // F4: share `sendBack15.sending` with manual send-backs, retries, bring-back, and Mark as delivered.
        guard !sendBack15.sending.contains(id), !sendBackBlocked(id, delivering: deliveringHere, delivered: deliveryHolds) else { return }
        sendBack15.sending.insert(id)
        defer { sendBack15.sending.remove(id) }
        let board = "\(store)", pinned = store, runner = AppModel.toolRunner
        let repoFolder = job.repo.flatMap { helper?.repos[$0]?.folder }.map(URL.init(fileURLWithPath:))
        var steps = steps(card: id, pr: job.pr, since: job.ask.id)
        steps.record = { plan, progress in
            await MainActor.run {
                self.sendBack15.verifiedApprovals[id] = nil
                return self.updateLedger {
                    $0.held[id] = nil
                    $0.handled[id] = job.ask
                    $0.conflictHelp[id] = nil
                    $0.conflictAutoSent[id] = conflictSentMarker(pr: job.pr, head: plan.head)
                    $0.followed[id] = SentBack(plan: plan, progress: progress, at: $0.followed[id]?.at ?? Date(), board: $0.followed[id]?.board ?? board)
                }
            }
        }
        let readLatestAsk: @Sendable () async -> Result<TrelloComment?, SendBackProblem> = {
            let r = await Web.load(CherryWriter().comments(card: id), store: pinned)
            guard r.status == 200, let comments = try? decodeComments(r.data) else {
                return .failure(SendBackProblem(message: String(localized: "The card's comments could not be read.", table: "SendBack", bundle: .cherry)))
            }
            return .success(latestAsk(comments))
        }
        let alreadySent = job.head.map { conflictAlreadySent(sendBack15.ledger.conflictAutoSent[id], pr: job.pr, head: $0) } ?? false
        let result = await performConflictSendBack(
            expectedPR: job.pr,
            ask: job.ask,
            alreadyAutoSent: alreadySent,
            board: board,
            steps: steps,
            readLatestAsk: readLatestAsk,
            inspectConflicts: { pr, current in
                await Task.detached { inspectPRConflicts(pr: pr, current: current, repoFolder: repoFolder, runner: runner) }.value
            })
        switch result {
        case .success(.checked(.mergeable(let current))):
            sendBack15.conflictCheckedAt[id] = nil
            sendBack15.verifiedApprovals[id] = ApprovalVerification(pr: job.pr, head: current.headRefOid, ask: job.ask)
            if sendBack15.ledger.conflictHelp[id] != nil { updateLedger { $0.conflictHelp[id] = nil } }
        case .success(.sent(let outcome)):
            sendBack15.retryAt[id] = nil
            sendBack15.conflictCheckedAt[id] = nil
            sendBack15.verifiedApprovals[id] = nil
            updateLedger {
                $0.held[id] = nil
                $0.handled[id] = job.ask
                $0.conflictHelp[id] = nil
                $0.conflictAutoSent[id] = conflictSentMarker(pr: job.pr, head: outcome.plan.head)
                $0.followed[id] = SentBack(plan: outcome.plan, progress: outcome.progress, at: $0.followed[id]?.at ?? Date(), board: $0.followed[id]?.board ?? board)
            }
            say(([String(localized: "\(job.title) has merge conflicts and went back to the builder.", table: "SendBack", bundle: .cherry)]
                 + outcome.warnings.map { String(localized: "Still to do: \($0)", table: "SendBack", bundle: .cherry) }).joined(separator: " "))
            hurryTrello()
        case .success(.escalated(let help)):
            sendBack15.conflictCheckedAt[id] = nil
            sendBack15.verifiedApprovals[id] = nil
            updateLedger {
                $0.conflictHelp[id] = help
                if !help.commented { $0.owed[id, default: []].append(help.helpText) }
            }
            say(conflictHelpNotice(title: job.title, help: help))
            hurryTrello()
        case .success(.checked(.unknown)):
            sendBack15.verifiedApprovals[id] = nil
            sendBack15.conflictCheckedAt[id] = Date().addingTimeInterval(15)
        case .success(.checked), .failure:
            sendBack15.verifiedApprovals[id] = nil
            sendBack15.conflictCheckedAt[id] = Date().addingTimeInterval(sendBackRetry)
        }
    }

    /// Re-checks PR conflicts before restoring an approval when the builder stopped without pushing (CF-494 F3).
    func recheckNoPushConflictForCard(id: String, state: CardState?, head: String, ask: TrelloComment?) async -> NoPushConflictOutcome {
        let board = "\(store)", runner = AppModel.toolRunner
        let repoFolder = state?.repo.flatMap { helper?.repos[$0]?.folder }.map(URL.init(fileURLWithPath:))
        return await recheckNoPushConflict(
            pr: state?.pr,
            head: head,
            ask: ask,
            board: board,
            readPR: {
                guard let pr = state?.pr else {
                    return .failure(SendBackProblem(message: String(localized: "The pull request is no longer open.", table: "SendBack", bundle: .cherry)))
                }
                return await Task.detached { readPRMergeState(pr, runner: runner) }.value
            },
            inspectConflicts: { pr, current in
                await Task.detached { inspectPRConflicts(pr: pr, current: current, repoFolder: repoFolder, runner: runner) }.value
            })
    }

    func conflictHelpNotice(title: String, help: ConflictHelpState) -> String {
        let files = help.conflicts.map(\.file).joined(separator: ", ")
        if files.isEmpty {
            return String(localized: "\(title) still has merge conflicts after the builder stopped. Your help is needed to resolve them.", table: "SendBack", bundle: .cherry)
        }
        return String(localized: "\(title) still has merge conflicts after the builder stopped. Your help is needed on \(files).", table: "SendBack", bundle: .cherry)
    }
}
