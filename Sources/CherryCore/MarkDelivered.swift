import Foundation

// CF-312: a card that waits in Needs you can be closed as delivered from the Decisions screen, when its work is already
// done (CF-296 waited there although Sergio had accepted the no-op twice). Only the user does it, from the app: no MCP
// tool, command or agent route moves a card, and CherryAgent takes a write only as the user or the dispatcher.
//
// How it stops the agents: the dispatcher stops tracking a card that someone moved to Done by hand (engine.mjs, tick:
// "moved to Done by hand; stop tracking"), so it resumes no thread and asks nothing more. The move goes first and only
// while the card is still in Needs you and the dispatcher has not commented since the ask shown; the comment comes
// after, signed ("Marked delivered | …"), so even a dispatcher tick that still saw the card in Needs you reads it as a
// bot's comment and never as an answer.

/// The longest reason the user can type. The comment stays short.
public let deliveredReasonLimit = 500

/// The comment's signature. The dispatcher skips signed comments when it looks for an answer.
public let deliveredSignature = "Marked delivered |"

extension Decision {
    /// Only a card that waits in Needs you can be marked delivered.
    public var canMarkDelivered: Bool { card?.list == .needsYou }
}

/// Why a reason cannot be used, or nil. Checked before anything changes, so nothing is ever cut.
public func deliveredReasonProblem(_ reason: String) -> String? {
    let n = normalizedNote(reason).count
    return n > deliveredReasonLimit ? coreText("The reason is %lld characters long; the most is %lld.", table: "MarkDelivered", n, deliveredReasonLimit) : nil
}

/// The comment posted on the card, as the user. English: the dispatcher and later agents read it.
public func deliveredComment(reason: String, at: Date, timeZone: TimeZone = .current) -> String {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = timeZone; f.dateFormat = "yyyy-MM-dd 'at' HH:mm (xxx)"
    let r = normalizedNote(reason)
    var text = "\(deliveredSignature) Sergio marked this card delivered from Decisions on \(f.string(from: at)). The work is already done; nothing more is built on this card."
    if !r.isEmpty { text += "\nReason:\n" + r.split(separator: "\n", omittingEmptySubsequences: false).map { "> " + $0 }.joined(separator: "\n") }
    return text
}

/// What the app can do, as closures so tests run it without CherryAgent.
public struct DeliveredSteps: Sendable {
    /// Moves the card from Needs you to Done, only if it is still in Needs you and the dispatcher has not commented since
    /// the ask (CherryAgent's `ifList` and `ifNoNewerThan`). The HTTP status, nil when nothing answered, and the error.
    public var moveToDone: @Sendable () async -> (status: Int?, error: String)
    public var comment: @Sendable (_ text: String) async -> SendBackProblem?

    public init(moveToDone: @escaping @Sendable () async -> (status: Int?, error: String), comment: @escaping @Sendable (String) async -> SendBackProblem?) {
        self.moveToDone = moveToDone; self.comment = comment
    }
}

public struct DeliveredOutcome: Equatable, Sendable {
    /// The comment, posted or still owed.
    public var comment: String
    public var commented: Bool
}

/// Moves the card to Done, then posts the comment. If the move fails nothing changed; a comment that failed is owed and
/// posted later, because the card is already Done.
public func performMarkDelivered(_ decision: Decision, reason: String, now: Date, timeZone: TimeZone = .current,
                                 steps: DeliveredSteps) async -> Result<DeliveredOutcome, SendBackProblem> {
    guard decision.canMarkDelivered else { return .failure(SendBackProblem(message: coreText("Only a card that waits in Needs you can be marked delivered.", table: "MarkDelivered"))) }
    if let p = deliveredReasonProblem(reason) { return .failure(SendBackProblem(message: p)) }
    let moved = await steps.moveToDone()
    switch moved.status {
    case 200: break
    case 409: return .failure(SendBackProblem(message: coreText("The card changed since this decision was shown, so nothing was done. Look at it again.", table: "MarkDelivered")))
    default: return .failure(SendBackProblem(message: coreText("The card was not moved to Done: %@", table: "MarkDelivered", moved.error)))
    }
    let text = deliveredComment(reason: reason, at: now, timeZone: timeZone)
    return .success(DeliveredOutcome(comment: text, commented: await steps.comment(text) == nil))
}

extension SendBackLedger {
    /// A card marked delivered: no send-back is followed or held for it any more, so nothing tells its builder to go on or
    /// moves it out of Done. Owed comments stay; `comment` is added to them when it did not reach the card.
    public mutating func delivered(_ card: String, owing comment: String? = nil) {
        finish(card); held[card] = nil; handled[card] = nil
        if let comment { owed[card, default: []].append(comment) }
    }
}
