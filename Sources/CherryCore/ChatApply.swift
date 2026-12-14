import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// Apply for a chat proposal: one press turns what was shown into exactly one write,
// or into a refusal with a fresh before/after when the card changed since the proposal was checked.

/// The one write a chat proposal turns into when Apply is pressed.
public enum ChatWrite: Equatable, Sendable {
    case edit(String, name: String?, desc: String?)
    case comment(String, String)
    case move(String, ListKind)
    case create(ListKind, title: String, desc: String)
    /// A decision answer goes through the app's outbox (`AppModel.answer`, with Undo), so it is handed back, not sent here.
    case answer(String, String)
}

extension ChatSession {
    /// The proposal with this id in any turn.
    public func proposal(id: String) -> ChatProposalItem? {
        for turn in turns {
            if let item = turn.proposals.first(where: { $0.id == id }) { return item }
        }
        return nil
    }

    /// Turns a ready proposal into its write and marks it `applying`, so a second press writes nothing.
    /// When the card changed since the check, marks it stale with a fresh proposal (or nil) and returns nil.
    /// It does not validate again: the proposal was validated when it arrived.
    public mutating func apply(_ id: String, current: CardSnapshot?) -> ChatWrite? {
        guard let item = proposal(id: id), item.state == .ready else { return nil }
        let checked = item.checked
        if let reason = staleness(checked, current: current) {
            setState(id, .stale(reason, fresh: freshProposal(checked, current: current)))
            return nil
        }
        guard let write = chatWrite(checked.proposal) else {
            setState(id, .failed("This proposal is missing what it needs to be written."))
            return nil
        }
        setState(id, .applying)
        return write
    }

    /// Records how the write went. Only an `applying` item changes.
    public mutating func finished(_ id: String, ok: Bool, message: String = "") {
        guard proposal(id: id)?.state == .applying else { return }
        setState(id, ok ? .applied : .failed(message))
    }

    /// Puts a failed item back to `ready` so it can be applied again.
    @discardableResult
    public mutating func retry(_ id: String) -> Bool {
        guard case .failed? = proposal(id: id)?.state else { return false }
        setState(id, .ready)
        return true
    }

    /// Takes the fresh proposal of a stale item and makes it `ready`, but only after it passes `validate`
    /// against the board as it is now and, when a store is set, after it is saved.
    /// A fresh proposal the board now refuses becomes `refused(reason)` and keeps the refreshed preview.
    /// False when there is no fresh proposal, it is refused, or it could not be saved.
    @discardableResult
    public mutating func refresh(
        _ id: String,
        project: String,
        cards: [CardSnapshot],
        decisions: [Decision] = []
    ) -> Bool {
        guard case .stale(_, let fresh)? = proposal(id: id)?.state, let fresh else { return false }
        switch validate(fresh.proposal, project: project, cards: cards, decisions: decisions) {
        case .success(var checked):
            checked.refreshed = true
            return update(id, mustSave: true) { item in
                item.checked = checked
                item.state = .ready
            }
        case .failure(let refusal):
            update(id) { item in
                item.checked = fresh
                item.state = .refused(refusal.reason)
            }
            return false
        }
    }

    private mutating func setState(_ id: String, _ state: ChatProposalState) {
        update(id) { $0.state = state }
    }

    /// Changes one item and saves every proposal. With `mustSave`, the change is kept only when the save succeeds.
    @discardableResult
    private mutating func update(_ id: String, mustSave: Bool = false, _ change: (inout ChatProposalItem) -> Void) -> Bool {
        var next = turns
        var found = false
        for t in next.indices {
            if let i = next[t].proposals.firstIndex(where: { $0.id == id }) {
                change(&next[t].proposals[i])
                found = true
                break
            }
        }
        guard found else { return false }
        if let store {
            do {
                try store.save(next.flatMap(\.proposals))
            } catch {
                problem = "Could not save chat proposals: \(error.localizedDescription)"
                if mustSave { return false }
            }
        }
        turns = next
        return true
    }
}

/// The same change re-based on the current card: kind and `after` kept, `before` and snapshot from `current`.
/// Nil when the card is gone, is a different card, or (for an answer) has no open question.
func freshProposal(_ checked: CheckedProposal, current: CardSnapshot?) -> CheckedProposal? {
    guard let current, let saved = checked.snapshot, saved.card == current.card else { return nil }
    var proposal = checked.proposal
    switch proposal.kind {
    case .editTitle: proposal.before = current.title
    case .editText: proposal.before = current.desc
    case .move: proposal.before = current.list.rawValue
    case .comment, .create: break
    case .answerDecision:
        guard let ask = current.openAsk else { return nil }
        let question = classify(ask: ask.text, pr: nil).question
        proposal.before = question.isEmpty ? ask.text : question
    }
    return CheckedProposal(proposal: proposal, snapshot: current, refreshed: true)
}

/// The write a checked proposal stands for, exactly as displayed.
func chatWrite(_ p: ChatProposal) -> ChatWrite? {
    switch p.kind {
    case .editTitle:
        guard let card = p.card, let after = p.after else { return nil }
        return .edit(card, name: after, desc: nil)
    case .editText:
        guard let card = p.card, let after = p.after else { return nil }
        return .edit(card, name: nil, desc: after)
    case .comment:
        guard let card = p.card, let after = p.after else { return nil }
        return .comment(card, after)
    case .move:
        guard let card = p.card, let list = p.list else { return nil }
        return .move(card, list)
    case .create:
        guard let list = p.list, let title = p.title else { return nil }
        return .create(list, title: title, desc: p.after ?? "")
    case .answerDecision:
        guard let card = p.card, let after = p.after else { return nil }
        return .answer(card, after)
    }
}

/// The `CherryWriter` request for a write. Nil for `.answer` (it goes through the outbox),
/// and for a list with no known id.
public func chatRequest(_ write: ChatWrite, lists: [ListKind: String]) -> URLRequest? {
    let writer = CherryWriter()
    switch write {
    case .edit(let card, let name, let desc):
        return writer.edit(card: card, name: name, desc: desc)
    case .comment(let card, let text):
        return writer.comment(card: card, text: text)
    case .move(let card, let list):
        guard let id = lists[list] else { return nil }
        return writer.move(card: card, toList: id)
    case .create(let list, let title, let desc):
        guard let id = lists[list] else { return nil }
        return writer.create(list: id, name: title, desc: desc)
    case .answer:
        return nil
    }
}
