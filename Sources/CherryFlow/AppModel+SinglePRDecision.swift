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

    /// The single PR approval waiting on this card, for the card panel.
    func singlePRApproval(_ card: String) -> SinglePRApprovalAsk? {
        allDecisions.first { $0.card?.id == card }?.singlePR
    }
}
