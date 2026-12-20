import CherryCore
import Foundation

// CF-494: checks open approvals' PR mergeability on refresh, withholds unverified or base-stale approvals until
// confirmed MERGEABLE (persisted in `send-backs.json` so Mac and iPad match), automatically returns conflicting PRs to
// the builder (once per PR+head) using the shared per-card `sending` lock, and escalates unresolved conflicts with only
// the real conflicting files and each side's real intent.

extension AppModel {
    /// Checks open approvals' PR mergeability, polls base-branch tips to detect base advances (F7), and sends
    /// conflicting PRs back to the builder automatically (once per PR+head).
    func checkApprovalConflicts(_ data: DispatcherData, _ now: Date) {
        let board = "\(store)"
        refreshVerifiedBaseHeads(data, now, board: board)
        let jobs = conflictCheckJobs(
            decisions: snapshot.decisions,
            cards: data.cards,
            ledger: sendBack15.ledger,
            verified: sendBack15.ledger.verifiedApprovals,
            sending: sendBack15.sending,
            baseHeads: sendBack15.baseHeads,
            now: now,
            board: board)
        for job in jobs where (sendBack15.conflictCheckedAt[job.card].map { now >= $0 } ?? true)
            && !sendBackBlocked(job.card, delivering: deliveringHere, delivered: deliveryHolds) {
            Task { await checkApprovalConflict(job) }
        }
    }

    /// Polls remote base branch tips for verified approvals so a base advance immediately suspends and re-validates them (F7).
    private func refreshVerifiedBaseHeads(_ data: DispatcherData, _ now: Date, board: String) {
        var targets: [String: (pr: URL, branch: String)] = [:]
        for (id, v) in sendBack15.ledger.verifiedApprovals where sendBackEntryHere(v.board, current: board) {
            guard let repo = data.cards[id]?.repo ?? prRepoSlug(v.pr) else { continue }
            let key = baseHeadKey(repo: repo, branch: v.baseBranch)
            if targets[key] == nil, !sendBack15.baseHeadsChecking.contains(key),
               sendBack15.baseHeadsCheckedAt[key].map({ now >= $0 }) ?? true {
                targets[key] = (v.pr, v.baseBranch)
            }
        }
        let runner = AppModel.toolRunner
        for (key, target) in targets {
            sendBack15.baseHeadsChecking.insert(key)
            Task {
                defer { sendBack15.baseHeadsChecking.remove(key) }
                let sha = await Task.detached { readBaseBranchHead(pr: target.pr, baseBranch: target.branch, runner: runner) }.value
                sendBack15.baseHeadsCheckedAt[key] = Date().addingTimeInterval(15)
                guard let sha else { return }
                let changed = sendBack15.baseHeads[key] != sha
                sendBack15.baseHeads[key] = sha
                if changed {
                    // Clear any stale verified entries on this base branch so the iPad's send-backs.json suspends them too.
                    updateLedger { ledger in
                        for (cardID, v) in ledger.verifiedApprovals where sendBackEntryHere(v.board, current: board) {
                            let repo = data.cards[cardID]?.repo ?? prRepoSlug(v.pr) ?? ""
                            if baseHeadKey(repo: repo, branch: v.baseBranch) == key,
                               !v.matchesBaseHead(sha) {
                                ledger.verifiedApprovals[cardID] = nil
                            }
                        }
                    }
                    followSendBacks()
                }
            }
        }
    }

    func readBaseHeadForPR(_ pr: URL?, baseBranch: String) async -> String? {
        guard let pr else { return nil }
        let runner = AppModel.toolRunner
        let sha = await Task.detached { readBaseBranchHead(pr: pr, baseBranch: baseBranch, runner: runner) }.value
        if let sha, let repo = prRepoSlug(pr) {
            sendBack15.baseHeads[baseHeadKey(repo: repo, branch: baseBranch)] = sha
        }
        return sha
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
                self.updateLedger {
                    $0.held[id] = nil
                    $0.handled[id] = job.ask
                    $0.verifiedApprovals[id] = nil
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
            let baseHead = await readBaseHeadForPR(job.pr, baseBranch: current.baseBranch)
            let verification = ApprovalVerification(
                pr: job.pr, head: current.headRefOid, ask: job.ask,
                baseBranch: current.baseBranch, baseHead: baseHead, verifiedAt: Date(), board: board)
            updateLedger {
                $0.verifiedApprovals[id] = verification
                $0.conflictHelp[id] = nil
                $0.conflictAutoSent[id] = nil
            }
        case .success(.sent(let outcome)):
            sendBack15.retryAt[id] = nil
            sendBack15.conflictCheckedAt[id] = nil
            updateLedger {
                $0.held[id] = nil
                $0.handled[id] = job.ask
                $0.verifiedApprovals[id] = nil
                $0.conflictHelp[id] = nil
                $0.conflictAutoSent[id] = conflictSentMarker(pr: job.pr, head: outcome.plan.head)
                $0.followed[id] = SentBack(plan: outcome.plan, progress: outcome.progress, at: $0.followed[id]?.at ?? Date(), board: $0.followed[id]?.board ?? board)
            }
            say(([String(localized: "\(job.title) has merge conflicts and went back to the builder.", table: "SendBack", bundle: .cherry)]
                 + outcome.warnings.map { String(localized: "Still to do: \($0)", table: "SendBack", bundle: .cherry) }).joined(separator: " "))
            hurryTrello()
        case .success(.escalated(let help)):
            sendBack15.conflictCheckedAt[id] = nil
            updateLedger {
                $0.verifiedApprovals[id] = nil
                $0.conflictHelp[id] = help
                if !help.commented { $0.owed[id, default: []].append(help.helpText) }
            }
            say(conflictHelpNotice(title: job.title, help: help))
            hurryTrello()
        case .success(.checked(.unknown)):
            if sendBack15.ledger.verifiedApprovals[id] != nil { updateLedger { $0.verifiedApprovals[id] = nil } }
            sendBack15.conflictCheckedAt[id] = Date().addingTimeInterval(15)
        case .success(.checked), .failure:
            if sendBack15.ledger.verifiedApprovals[id] != nil { updateLedger { $0.verifiedApprovals[id] = nil } }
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
