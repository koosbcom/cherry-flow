import CherryCore
import Foundation

// CF-494: checks open approvals' PR mergeability on refresh and automatically returns conflicting PRs to the builder
// (once per head) so merge conflicts are resolved before being handed to the user. See ConflictGate.swift for the rules.

extension AppModel {
    /// Checks open approvals' PR mergeability and sends conflicting PRs back to the builder automatically (once per head).
    func checkApprovalConflicts(_ data: DispatcherData, _ now: Date) {
        let jobs = conflictCheckJobs(decisions: snapshot.decisions, cards: data.cards, ledger: sendBack15.ledger,
                                     sending: sendBack15.sending.union(sendBack15.checkingConflicts))
        for job in jobs where (sendBack15.conflictCheckedAt[job.card].map { now >= $0 } ?? true)
            && !sendBackBlocked(job.card, delivering: deliveringHere, delivered: deliveryHolds) {
            Task { await checkApprovalConflict(job) }
        }
    }

    private func checkApprovalConflict(_ job: ConflictCheckJob) async {
        let id = job.card
        guard !sendBack15.sending.contains(id), !sendBack15.checkingConflicts.contains(id),
              !sendBackBlocked(id, delivering: deliveringHere, delivered: deliveryHolds) else { return }
        sendBack15.checkingConflicts.insert(id)
        defer { sendBack15.checkingConflicts.remove(id) }
        let board = "\(store)"
        var steps = steps(card: id, pr: job.pr, since: job.ask.id)
        steps.record = { plan, progress in
            await MainActor.run {
                self.updateLedger {
                    $0.held[id] = nil
                    $0.handled[id] = job.ask
                    $0.conflictAutoSent[id] = plan.head
                    $0.followed[id] = SentBack(plan: plan, progress: progress, at: $0.followed[id]?.at ?? Date(), board: $0.followed[id]?.board ?? board)
                }
            }
        }
        switch await performConflictSendBack(ask: job.ask.text, steps: steps) {
        case .success(.sent(let outcome)):
            sendBack15.retryAt[id] = nil
            sendBack15.conflictCheckedAt[id] = nil
            updateLedger {
                $0.held[id] = nil
                $0.handled[id] = job.ask
                $0.conflictAutoSent[id] = outcome.plan.head
                $0.followed[id] = SentBack(plan: outcome.plan, progress: outcome.progress, at: $0.followed[id]?.at ?? Date(), board: $0.followed[id]?.board ?? board)
            }
            say(([String(localized: "\(job.title) has merge conflicts and went back to the builder.", table: "SendBack", bundle: .cherry)]
                 + outcome.warnings.map { String(localized: "Still to do: \($0)", table: "SendBack", bundle: .cherry) }).joined(separator: " "))
            hurryTrello()
        case .success(.checked(.unknown)):
            sendBack15.conflictCheckedAt[id] = Date().addingTimeInterval(15)
        case .success(.checked), .failure:
            sendBack15.conflictCheckedAt[id] = Date().addingTimeInterval(sendBackRetry)
        }
    }
}
