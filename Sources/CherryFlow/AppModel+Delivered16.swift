import CherryCore
import Foundation

// CF-312: "Mark as delivered" on the Decisions screen. The card moves to Done, only while it still waits in Needs you on
// the ask shown, and gets a signed comment as the user. See Sources/CherryCore/MarkDelivered.swift for the rules.

struct DeliveredState {
    /// The optional reason typed for each card.
    var reasons: [String: String] = [:]
    /// Cards being marked delivered.
    var marking: Set<String> = []
    /// Cards already moved to Done, so the action is not offered again before the board is read once more.
    var marked: Set<String> = []
}

extension AppModel {
    /// Offered for a card in Needs you, on Cherry Flow or the sample board, while no answer for it is on its way.
    func canMarkDelivered(_ d: Decision) -> Bool {
        guard d.canMarkDelivered, let id = d.card?.id else { return false }
        return onCherry && !answered(id) && !sendBack15.sending.contains(id) && !delivered16.marked.contains(id)
    }

    func markDelivered(_ decision: Decision) {
        guard canMarkDelivered(decision), let card = decision.card, !delivered16.marking.contains(card.id) else { return }
        let reason = delivered16.reasons[card.id] ?? ""
        if let problem = deliveredReasonProblem(reason) { say(problem); return }
        if sample {
            delivered16.reasons[card.id] = nil
            say(String(localized: "Sample board: \(card.title) would move to Done", table: "MarkDelivered", bundle: .cherry))
            return
        }
        guard let done = lists[.done], let needs = lists[.needsYou] else { say(String(localized: "Done is not on the board.", table: "MarkDelivered", bundle: .cherry)); return }
        let id = card.id, since = decision.ask?.id
        let steps = DeliveredSteps(
            moveToDone: {
                // CherryAgent checks both conditions in the same write: a 409 means the dispatcher moved on.
                let r = await Web.load(CherryWriter().move(card: id, toList: done, ifIn: needs, since: since))
                return (r.status, r.status == 200 ? "" : await self.agentError(r))
            },
            comment: { text in
                let r = await Web.load(CherryWriter().comment(card: id, text: text))
                return r.status == 200 ? nil : SendBackProblem(message: await self.agentError(r))
            })
        delivered16.marking.insert(id)
        Task {
            defer { delivered16.marking.remove(id) }
            switch await performMarkDelivered(decision, reason: reason, now: Date(), steps: steps) {
            case .success(let outcome):
                delivered16.reasons[id] = nil
                delivered16.marked.insert(id)
                forgetSendBacks(id, owing: outcome.commented ? nil : outcome.comment)
                say(outcome.commented
                    ? String(localized: "\(card.title) is marked delivered and moved to Done", table: "MarkDelivered", bundle: .cherry)
                    : String(localized: "\(card.title) moved to Done. Its comment is posted on a later look.", table: "MarkDelivered", bundle: .cherry))
            case .failure(let p):
                say(p.message)
            }
            hurryTrello()
        }
    }
}
