import CherryCore
import Foundation

// CF-494: checks open approvals' PR mergeability on refresh, withholds unverified or base-stale approvals until
// confirmed MERGEABLE (persisted in `send-backs.json` so Mac and iPad match), automatically returns conflicting PRs to
// the builder (once per PR+head, and the same for red checks) using the shared per-card `sending` lock, and escalates unresolved conflicts with only
// the real conflicting files and each side's real intent.

/// The base tips known at one moment, with their update counters.
struct BaseHeadMark {
    var heads: [String: String]
    var epochs: [String: UInt64]
}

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
            baseHeads: sendBack15.ledger.baseHeads,
            now: now,
            board: board)
        for job in jobs where (sendBack15.conflictCheckedAt[job.card].map { now >= $0 } ?? true)
            && !sendBackBlocked(job.card, delivering: deliveringHere, delivered: deliveryHolds) {
            Task { await checkApprovalConflict(job) }
        }
    }

    /// Polls remote base branch tips for verified approvals so a base advance immediately suspends and re-validates them (F7, F8).
    private func refreshVerifiedBaseHeads(_ data: DispatcherData, _ now: Date, board: String) {
        var targets: [String: (pr: URL, repo: String, branch: String)] = [:]
        for (id, v) in sendBack15.ledger.verifiedApprovals where sendBackEntryHere(v.board, current: board) {
            guard let repo = data.cards[id]?.repo ?? prRepoSlug(v.pr) else { continue }
            let key = baseHeadKey(repo: repo, branch: v.baseBranch)
            if targets[key] == nil, !sendBack15.baseHeadsChecking.contains(key),
               sendBack15.baseHeadsCheckedAt[key].map({ now >= $0 }) ?? true {
                targets[key] = (v.pr, repo, v.baseBranch)
            }
        }
        let runner = AppModel.toolRunner
        for (key, target) in targets {
            sendBack15.baseHeadsChecking.insert(key)
            let startedBase = sendBack15.ledger.baseHeads[key]
            let startedEpoch = sendBack15.baseHeadEpoch[key, default: 0]
            Task {
                defer { sendBack15.baseHeadsChecking.remove(key) }
                let sha = await Task.detached { readBaseBranchHead(pr: target.pr, baseBranch: target.branch, runner: runner) }.value
                sendBack15.baseHeadsCheckedAt[key] = Date().addingTimeInterval(15)
                guard let sha else { return }
                let concurrentlyUpdated = sendBack15.baseHeadEpoch[key, default: 0] != startedEpoch
                var outcome = BaseHeadCommitOutcome(changed: false, verifiedBaseHead: nil)
                updateLedger { ledger in
                    outcome = commitResolvedBaseHead(
                        repo: target.repo, branch: target.branch,
                        resolution: BaseHeadResolution(recordedBaseHead: sha, verifiedBaseHead: nil),
                        startedBaseHead: startedBase, concurrentlyUpdated: concurrentlyUpdated,
                        ledger: &ledger, cards: data.cards, board: board)
                }
                if outcome.changed {
                    sendBack15.baseHeadEpoch[key, default: 0] &+= 1
                    followSendBacks()
                }
            }
        }
    }

    /// The base tips known right now. Taken before a PR is read, to tell afterwards whether its base moved meanwhile.
    func baseHeadMark() -> BaseHeadMark { BaseHeadMark(heads: sendBack15.ledger.baseHeads, epochs: sendBack15.baseHeadEpoch) }

    /// Finds the base tip a `MERGEABLE` `gh pr view` check holds for (F7, F8): the live one, when it did not move since
    /// `before`. Discards late results whenever another check updated the base head while awaiting.
    func reconcileApprovalBaseHead(
        pr: URL,
        repo: String?,
        baseBranch: String,
        baseRefOid: String?,
        before: BaseHeadMark,
        board: String
    ) async -> String? {
        let slug = repo ?? prRepoSlug(pr) ?? ""
        guard !slug.isEmpty else { return nil }
        let key = baseHeadKey(repo: slug, branch: baseBranch)
        let startedBase = before.heads[key]
        let startedEpoch = before.epochs[key, default: 0]
        let runner = AppModel.toolRunner
        let res = await resolveVerifiedBaseHead(baseRefOid: baseRefOid, existingBaseHead: startedBase) {
            await Task.detached { readBaseBranchHead(pr: pr, baseBranch: baseBranch, runner: runner) }.value
        }
        let concurrentlyUpdated = sendBack15.baseHeadEpoch[key, default: 0] != startedEpoch
        var outcome = BaseHeadCommitOutcome(changed: false, verifiedBaseHead: nil)
        let cards = files.value?.cards ?? [:]
        updateLedger { ledger in
            outcome = commitResolvedBaseHead(
                repo: slug, branch: baseBranch, resolution: res,
                startedBaseHead: startedBase, concurrentlyUpdated: concurrentlyUpdated,
                ledger: &ledger, cards: cards, board: board)
        }
        if outcome.changed {
            sendBack15.baseHeadEpoch[key, default: 0] &+= 1
            followSendBacks()
        }
        return outcome.verifiedBaseHead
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
                    $0.markAutoSent(id, pr: job.pr, plan: plan)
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
        let redSent = job.head.map { conflictAlreadySent(sendBack15.ledger.redChecksSent[id], pr: job.pr, head: $0) } ?? false
        let before = baseHeadMark()
        let result = await performConflictSendBack(
            expectedPR: job.pr,
            ask: job.ask,
            alreadyAutoSent: alreadySent,
            redChecksSent: redSent,
            board: board,
            steps: steps,
            readLatestAsk: readLatestAsk,
            readRedChecks: { pr, head in await Task.detached { CherryCore.readRedChecks(pr, head: head, runner: runner) }.value },
            inspectConflicts: { pr, current in
                await Task.detached { inspectPRConflicts(pr: pr, current: current, repoFolder: repoFolder, runner: runner) }.value
            })
        switch result {
        case .success(.checked(.mergeable(let current))):
            if let verifiedBase = await reconcileApprovalBaseHead(pr: job.pr, repo: job.repo, baseBranch: current.baseBranch, baseRefOid: current.baseRefOid, before: before, board: board) {
                sendBack15.conflictCheckedAt[id] = nil
                let verification = ApprovalVerification(
                    pr: job.pr, head: current.headRefOid, ask: job.ask,
                    baseBranch: current.baseBranch, baseHead: verifiedBase, verifiedAt: Date(), board: board)
                updateLedger {
                    $0.verifiedApprovals[id] = verification
                    $0.conflictHelp[id] = nil
                    $0.conflictAutoSent[id] = nil
                }
            } else {
                if sendBack15.ledger.verifiedApprovals[id] != nil { updateLedger { $0.verifiedApprovals[id] = nil } }
                sendBack15.conflictCheckedAt[id] = Date().addingTimeInterval(15)
            }
        case .success(.sent(let outcome)):
            sendBack15.retryAt[id] = nil
            sendBack15.conflictCheckedAt[id] = nil
            updateLedger {
                $0.held[id] = nil
                $0.handled[id] = job.ask
                $0.verifiedApprovals[id] = nil
                $0.conflictHelp[id] = nil
                $0.markAutoSent(id, pr: job.pr, plan: outcome.plan)
                $0.followed[id] = SentBack(plan: outcome.plan, progress: outcome.progress, at: $0.followed[id]?.at ?? Date(), board: $0.followed[id]?.board ?? board)
            }
            say(([outcome.plan.forRedChecks == true
                    ? String(localized: "\(job.title) has failed checks and went back to the builder.", table: "SendBack", bundle: .cherry)
                    : String(localized: "\(job.title) has merge conflicts and went back to the builder.", table: "SendBack", bundle: .cherry)]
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
