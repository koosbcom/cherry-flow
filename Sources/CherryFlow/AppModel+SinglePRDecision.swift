import CherryCore
import Foundation

// CF-607: decisions as the screens show them. An `approve single PR` ask points at the deliverable's panel, and
// "Open the card" names Trello only on a Trello board.

extension AppModel {
    func onScreen(_ d: Decision) -> Decision {
        let board = onBoard(d, trello: !onCherry)
        guard let card = d.card?.id else { return board }
        return withSinglePRApproval(board, deliverables: book.deliverables) { cardComments(card) }
    }

    /// Opens the deliverable at its Approve single PR panel, leaving a project filter that would hide it.
    func openSinglePRApproval(_ id: String) {
        guard let d = book.deliverables.first(where: { $0.id == id }) else { return }
        project = projectShowing(d, selected: project)
        openDeliverable(id)
        singlePRFocus = id
    }

    /// The single PR approval waiting on this card, for the card panel.
    func singlePRApproval(_ card: String) -> SinglePRApprovalAsk? {
        allDecisions.first { $0.card?.id == card }?.singlePR
    }
}
