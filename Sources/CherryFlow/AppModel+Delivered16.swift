import CherryCore
import Foundation

// CF-312: "Mark as delivered" on the Decisions screen. The card moves to Done and gets a signed comment as the user, in
// one write to the store the click was made on, only while it still waits in Needs you on the question shown. See
// Sources/CherryCore/MarkDelivered.swift for the rules.

struct DeliveredState {
    /// The optional reason typed for each card.
    var reasons: [String: String] = [:]
    /// Cards being marked delivered.
    var marking: Set<String> = []
    /// Cards already moved to Done, by store, so the action is not offered again before that board is read once more.
    var marked: Set<String> = []
}

extension AppModel {
    /// The key of a card on the store it lives in: two stores can hold the same card id.
    func deliveredKey(_ card: String, on store: CardStore) -> String { "\(store)|\(card)" }

    /// Cards marked delivered on the current store.
    var markedDelivered: Set<String> {
        Set(delivered16.marked.compactMap { k in k.hasPrefix("\(store)|") ? String(k.dropFirst("\(store)|".count)) : nil })
    }

    /// Offered for a card in Needs you, on Cherry Flow or the sample board, also when an answer was already given.
    func canMarkDelivered(_ d: Decision) -> Bool {
        guard d.canMarkDelivered, let id = d.card?.id else { return false }
        return onCherry && !markedDelivered.contains(id)
    }

    /// Why the action waits, or nil: an answer about to be sent, or a send-back under way, goes first.
    func deliveryWait(_ d: Decision) -> String? {
        guard let id = d.card?.id else { return nil }
        if outbox.items.contains(where: { $0.id == id }) { return String(localized: "An answer to this card is about to be sent. Undo it first, or wait until it is sent.", table: "MarkDelivered", bundle: .cherry) }
        if sendBack15.sending.contains(id) { return String(localized: "A send-back of this card is under way. Wait until it is done.", table: "MarkDelivered", bundle: .cherry) }
        return nil
    }

    /// Cards whose answer is with the dispatcher (so they left the decisions) while they still wait in Needs you, such as a
    /// builder that found the work already done. Marking them delivered closes them.
    var answeredStillWaiting: [Decision] {
        withoutSentBack(snapshot.decisions, ledger: sendBack15.ledger).filter { d in
            guard let id = d.card?.id, project == nil || d.card?.project == project else { return false }
            return !allDecisions.contains { $0.card?.id == id } && canMarkDelivered(d)
        }
    }

    func markDelivered(_ decision: Decision) {
        guard canMarkDelivered(decision), let card = decision.card, !delivered16.marking.contains(card.id) else { return }
        if let wait = deliveryWait(decision) { say(wait); return }
        let reason = delivered16.reasons[card.id] ?? ""
        if let problem = deliveredReasonProblem(reason) { say(problem); return }
        if sample {
            delivered16.reasons[card.id] = nil
            say(String(localized: "Sample board: \(card.title) would move to Done", table: "MarkDelivered", bundle: .cherry))
            return
        }
        // Every request goes to the store the click was made on, even if the dispatcher's config switches it meanwhile.
        let pinned = store
        guard case .cherry = pinned, let done = lists[.done], let needs = lists[.needsYou] else { say(String(localized: "Done is not on the board.", table: "MarkDelivered", bundle: .cherry)); return }
        let id = card.id
        let steps = DeliveredSteps(
            readComments: {
                let r = await Web.load(CherryWriter().comments(card: id), store: pinned)
                return r.status == 200 ? try? decodeComments(r.data) : nil
            },
            deliver: { since, text in
                // CherryAgent checks both conditions and makes the move and the comment in one transaction.
                let r = await Web.load(CherryWriter().move(card: id, toList: done, ifIn: needs, since: since, comment: text), store: pinned)
                return (r.status, r.status == 200 ? "" : await self.agentError(r))
            })
        delivered16.marking.insert(id)
        Task {
            defer { delivered16.marking.remove(id) }
            let result = await performMarkDelivered(decision, reason: reason, now: Date(), steps: steps)
            if case .success = result {
                delivered16.marked.insert(deliveredKey(id, on: pinned))
                delivered16.reasons[id] = nil
                // The local follow-ups belong to that board; after a switch they name other cards.
                if store == pinned { forgetSendBacks(id); forgetAnswer(id) }
            }
            switch result {
            case .success: say(String(localized: "\(card.title) is marked delivered and moved to Done", table: "MarkDelivered", bundle: .cherry))
            case .failure(let p): say(p.message)
            }
            hurryTrello()
        }
    }
}
