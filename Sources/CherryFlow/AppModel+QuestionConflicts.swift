import CherryCore
import Foundation

// A question on a card with a pull request is checked for merge conflicts before it shows. The rules are in
// Sources/CherryCore/QuestionConflicts.swift.

extension AppModel {
    func checkQuestionConflicts(_ data: DispatcherData, _ now: Date) {
        let board = "\(store)"
        let busy = sendBack15.sending.union(snapshot.decisions.compactMap { $0.card?.id }.filter { answered($0) })
        for job in questionConflictJobs(decisions: snapshot.decisions, cards: data.cards, ledger: sendBack15.ledger, busy: busy, now: now, board: board)
        where (sendBack15.questionCheckAt[job.card].map { now >= $0 } ?? true)
            && !sendBackBlocked(job.card, delivering: deliveringHere, delivered: deliveryHolds) {
            Task { await checkQuestion(job, board: board) }
        }
    }

    private func checkQuestion(_ job: QuestionConflictJob, board: String) async {
        let id = job.card
        guard !sendBack15.sending.contains(id), !answered(id) else { return }
        sendBack15.sending.insert(id)
        defer { sendBack15.sending.remove(id) }
        let runner = AppModel.toolRunner
        let repoFolder = job.repo.flatMap { helper?.repos[$0]?.folder }.map(URL.init(fileURLWithPath:))
        let outcome = await CherryCore.checkQuestionConflict(
            job, sentMarker: sendBack15.ledger.questionConflictSent[id], previous: sendBack15.ledger.questionChecks[id], now: Date(), board: board,
            readPR: { await Task.detached { readPRMergeState(job.pr, runner: runner) }.value },
            answer: { text in await self.answerWithoutUndo(card: id, title: job.title, text: text, ask: job.ask) },
            inspectConflicts: { current in
                await Task.detached { inspectPRConflicts(pr: job.pr, current: current, repoFolder: repoFolder, runner: runner) }.value
            })
        switch outcome {
        case .checked(let check):
            sendBack15.questionCheckAt[id] = nil
            updateLedger { $0.questionChecks[id] = check }
        case .sent(let check, let head):
            sendBack15.questionCheckAt[id] = nil
            updateLedger {
                $0.questionChecks[id] = check
                $0.questionConflictSent[id] = conflictSentMarker(pr: job.pr, head: head)
            }
            say(String(localized: "\(job.title) has merge conflicts and went back to the builder.", table: "SendBack", bundle: .cherry))
            hurryTrello()
        case .retry(let wait):
            sendBack15.questionCheckAt[id] = Date().addingTimeInterval(wait)
        }
    }
}
