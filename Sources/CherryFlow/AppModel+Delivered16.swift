import CherryCore
import Foundation

// CF-312: "Mark as delivered" on the Decisions screen. The card moves to Done and gets a signed comment as the user, in
// one write to the board the decision on screen was read from, only while it still waits in Needs you on the question
// shown. See Sources/CherryCore/MarkDelivered.swift for the rules.

struct DeliveredState {
    /// The optional reason typed for each card, by store.
    var reasons: [String: String] = [:]
    /// Cards being marked delivered, by store.
    var marking: Set<String> = []
    /// Cards moved to Done, by store, so the action is not offered again before that board is read once more.
    var marked: Set<String> = []
    /// Deliveries whose answer never came, by store, with when the try ended: the card may be Done. Send-backs wait until
    /// a board read begun after that shows where the card is.
    var unsure: [String: Date] = [:]
}

extension AppModel {
    /// The key of a card on the store it lives in: two stores can hold the same card id.
    func deliveredKey(_ card: String, on store: CardStore) -> String { "\(store)|\(card)" }

    private func onThisStore(_ keys: some Sequence<String>) -> Set<String> {
        let prefix = "\(store)|"
        return Set(keys.compactMap { $0.hasPrefix(prefix) ? String($0.dropFirst(prefix.count)) : nil })
    }

    /// Cards marked delivered on the current store.
    var markedDelivered: Set<String> { onThisStore(delivered16.marked) }

    /// Cards being marked delivered on the current store.
    var deliveringHere: Set<String> { onThisStore(delivered16.marking) }

    /// Cards a send-back must leave alone: marked delivered, or maybe delivered while the board has not said yet.
    var deliveryHolds: Set<String> { markedDelivered.union(onThisStore(delivered16.unsure.keys)) }

    /// Why a reply to this card cannot start now, or nil.
    func deliveryBusy(_ card: String) -> String? {
        delivered16.marking.contains(deliveredKey(card, on: store)) ? String(localized: "This card is being marked delivered.", table: "MarkDelivered", bundle: .cherry) : nil
    }

    /// The board on screen was read from the store requests now go to; after a switch it waits for the new board.
    private var boardOnScreenIsCurrent: Bool { sample || (snapshotStore == store && snapshotFolder == folder && boardReadBegun != nil) }

    /// The builder the current folder's dispatcher has for the card, or nil when its files are from another folder or stale.
    private func currentBuilder(_ card: String) -> String? {
        filesFolder == folder && files.problem == nil ? files.value?.cards[card]?.builder : nil
    }

    /// Offered for every card in Needs you, on Cherry Flow or the sample board, also when an answer was already given.
    func canMarkDelivered(_ d: Decision) -> Bool {
        guard d.canMarkDelivered, let id = d.card?.id else { return false }
        return onCherry && boardOnScreenIsCurrent && !markedDelivered.contains(id)
    }

    /// Why the action waits, or nil: an answer about to be sent, or a send-back under way, goes first.
    func deliveryWait(_ d: Decision) -> String? {
        guard let id = d.card?.id else { return nil }
        if outbox.items.contains(where: { $0.id == id }) { return String(localized: "An answer to this card is about to be sent. Undo it first, or wait until it is sent.", table: "MarkDelivered", bundle: .cherry) }
        if sendBack15.sending.contains(id) { return String(localized: "A send-back of this card is under way. Wait until it is done.", table: "MarkDelivered", bundle: .cherry) }
        if let told = deliveryWaitForSendBack(sendBack15.ledger, card: id, board: "\(store)", builder: currentBuilder(id)) { return told }
        return nil
    }

    /// Cards in Needs you that left the decisions list (an answer with the dispatcher, a send-back held or followed) while
    /// they still wait there. Marking them delivered closes them.
    var answeredStillWaiting: [Decision] {
        snapshot.decisions.filter { d in
            guard let id = d.card?.id, project == nil || d.card?.project == project else { return false }
            return !allDecisions.contains { $0.card?.id == id } && canMarkDelivered(d)
        }
    }

    func markDelivered(_ decision: Decision) {
        guard canMarkDelivered(decision), let card = decision.card, !delivered16.marking.contains(deliveredKey(card.id, on: store)) else { return }
        if let wait = deliveryWait(decision) { say(wait); return }
        let reason = delivered16.reasons[deliveredKey(card.id, on: store)] ?? ""
        if let problem = deliveredReasonProblem(reason) { say(problem); return }
        if sample {
            delivered16.reasons[deliveredKey(card.id, on: store)] = nil
            say(String(localized: "Sample board: \(card.title) would move to Done", table: "MarkDelivered", bundle: .cherry))
            return
        }
        // The decision, the list ids and every request belong to one board: the one on screen, read from this store.
        let pinned = store
        // The dispatcher folder too: its state.json is read for the builder to stop, so it must be the board's own (F8).
        guard case .cherry = pinned, snapshotStore == pinned, snapshotFolder == folder, let done = lists[.done], let needs = lists[.needsYou] else {
            say(String(localized: "The board is being read again. Try in a moment.", table: "MarkDelivered", bundle: .cherry)); return
        }
        let id = card.id, folder = folder, helper = helper, node = Node.find(dispatcher: folder)
        let steps = DeliveredSteps(
            readComments: {
                let r = await Web.load(CherryWriter().comments(card: id), store: pinned)
                return r.status == 200 ? try? decodeComments(r.data) : nil
            },
            stopBuilder: {
                // F8: the card's builder, from a fresh read of the dispatcher's state, is stopped and confirmed stopped before
                // the card is Done. Anything that cannot be confirmed leaves the card where it is.
                func failed(_ why: String) -> SendBackProblem { SendBackProblem(message: String(localized: "The builder could not be stopped, so nothing was done: \(why)", table: "MarkDelivered", bundle: .cherry)) }
                let read = await Task.detached { Result { try readDispatcherState(folder) } }.value
                guard case .success(let state) = read else { return failed(String(localized: "the dispatcher's state could not be read.", table: "MarkDelivered", bundle: .cherry)) }
                guard let builder = state.cards[id]?.builder, !builder.isEmpty else { return nil }
                guard let helper, let node else { return failed(String(localized: "t3ctl or node was not found.", table: "MarkDelivered", bundle: .cherry)) }
                do { _ = try await node.run(builderStopArgs(t3ctl: helper.t3ctl, thread: builder)) } catch { return failed("\(error)") }
                for _ in 0..<5 { // the interrupt takes a moment to settle
                    if let out = try? await node.run(builderStatusArgs(t3ctl: helper.t3ctl, thread: builder)), builderStopped(statusJSON: out) { return nil }
                    try? await Task.sleep(for: .seconds(1))
                }
                return SendBackProblem(message: String(localized: "The builder did not confirm it stopped, so nothing was done. Try again in a moment.", table: "MarkDelivered", bundle: .cherry))
            },
            deliver: { since, text in
                // CherryAgent checks both conditions and makes the move and the comment in one transaction.
                let r = await Web.load(CherryWriter().move(card: id, toList: done, ifIn: needs, since: since, comment: text), store: pinned)
                return (r.status, r.status == 200 ? "" : await self.agentError(r))
            })
        delivered16.marking.insert(deliveredKey(id, on: pinned))
        Task {
            defer { delivered16.marking.remove(deliveredKey(id, on: pinned)) }
            let result = await performMarkDelivered(decision, reason: reason, now: Date(), steps: steps)
            let key = deliveredKey(id, on: pinned)
            switch result {
            case .success:
                delivered16.marked.insert(key)
                delivered16.reasons[key] = nil
                // The local follow-ups belong to that board; after a switch they name other cards.
                if store == pinned { forgetSendBacks(id, board: "\(pinned)", builder: currentBuilder(id)); forgetAnswer(id) }
                say(String(localized: "\(card.title) is marked delivered and moved to Done", table: "MarkDelivered", bundle: .cherry))
            case .failure(let p):
                // No answer: the write may have committed. Send-backs keep away until a later read says.
                if p.unknownOutcome { delivered16.unsure[key] = Date() }
                say(p.message)
            }
            hurryTrello()
        }
    }

    /// After each board read: a delivery whose answer never came is settled by where the card now is.
    func reconcileDeliveries() {
        guard let read = boardReadBegun, let current = snapshotStore else { return }
        for (key, triedAt) in delivered16.unsure where key.hasPrefix("\(current)|") {
            let id = String(key.dropFirst("\(current)|".count))
            guard let done = deliveryReconciled(list: snapshot.tasks.first { $0.id == id }?.list, readBegun: read, triedAt: triedAt) else { continue }
            delivered16.unsure[key] = nil
            if done {
                delivered16.marked.insert(key)
                if store == current { forgetSendBacks(id, board: "\(current)", builder: currentBuilder(id)); forgetAnswer(id) }
            }
        }
    }
}
