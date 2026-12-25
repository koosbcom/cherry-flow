import Foundation

// CF-312: a card that waits in Needs you can be closed as delivered from the Decisions screen, when its work is already
// done (CF-296 waited there although Sergio had accepted the no-op twice). Only the user does it, from the app: no MCP
// tool, command or agent route moves a card, and CherryAgent takes a write only as the user or the dispatcher.
//
// How it stops the agents: the dispatcher stops tracking a card that someone moved to Done by hand (engine.mjs, tick:
// "moved to Done by hand; stop tracking"), so it resumes no thread and asks nothing more. The move and the comment are
// one write, made only while the card is still in Needs you and the dispatcher has not commented since the comments
// were read; the comment is signed ("Marked delivered | …"), so even a dispatcher tick that still saw the card in
// Needs you reads it as a bot's comment and never as an answer.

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

/// What the comments read just before the write allow. `since` is the newest comment seen: the write is refused if the
/// dispatcher comments after it, while comments it already made (a status line, a nudge) do not stop the delivery.
public enum DeliveryCheck: Equatable, Sendable {
    case go(since: String?)
    case refuse(String)
}

/// Checks the card's comments, read fresh, against the decision on screen. `readsReplies` is false only where the
/// dispatcher ignores replies: an approval, which only a merge ends, and a stopped card, which it skips.
public func deliveryCheck(comments: [TrelloComment], shown: TrelloComment?, readsReplies: Bool = true) -> DeliveryCheck {
    let latest = latestAsk(comments)
    let same: Bool
    if let a = latest?.id, let b = shown?.id { same = a == b } else { same = latest?.at == shown?.at }
    if !same {
        return .refuse(coreText("The dispatcher asked something new on this card, so nothing was done. Look at it again.", table: "MarkDelivered"))
    }
    // The dispatcher already took an answer and resumed an agent: that agent owns the card now.
    let after = comments.filter { c in shown.map { c.at > $0.at } ?? true }
    // On a stopped card (or an approval) such a receipt is history: the dispatcher resumes nothing there any more.
    if readsReplies, after.contains(where: { $0.text.hasPrefix("Dispatcher | Got Sergio's answer") }) {
        return .refuse(coreText("The dispatcher already passed an answer on and resumed the card, so nothing was done.", table: "MarkDelivered"))
    }
    // A reply the dispatcher has not taken yet would resume an agent in a tick that already saw the card in Needs you.
    if readsReplies, after.contains(where: { !looksSigned($0.text) }) {
        return .refuse(coreText("A reply on this card still waits for the dispatcher, and it would resume the card. Mark it delivered once the dispatcher has taken it.", table: "MarkDelivered"))
    }
        func number(_ id: String?) -> Int64? { id.flatMap { $0.hasPrefix("c") ? Int64($0.dropFirst()) : nil } }
    let newest = comments.compactMap { c in number(c.id).map { ($0, c.id!) } }.max { $0.0 < $1.0 }?.1
    return .go(since: newest ?? shown?.id)
}

/// What the app can do, as closures so tests run it without CherryAgent.
public struct DeliveredSteps: Sendable {
    /// The card's comments, read again right before the write. Nil when they could not be read.
    public var readComments: @Sendable () async -> [TrelloComment]?
    /// One write: the card moves from Needs you to Done and gets the comment, both or neither, and only while it is still in
    /// Needs you and the dispatcher has not commented after `since` (CherryAgent's `ifList` and `ifNoNewerThan`). The
    /// HTTP status, nil when nothing answered, and the error.
    public var deliver: @Sendable (_ since: String?, _ comment: String) async -> (status: Int?, error: String)
    /// Stops the card's builder thread, if it has one, and confirms it stopped (F8). Nil when it is stopped or there is none;
    /// otherwise why not, and nothing is written.
    public var stopBuilder: @Sendable () async -> SendBackProblem?

    public init(readComments: @escaping @Sendable () async -> [TrelloComment]?, stopBuilder: @escaping @Sendable () async -> SendBackProblem? = { nil },
                deliver: @escaping @Sendable (String?, String) async -> (status: Int?, error: String)) {
        self.readComments = readComments; self.stopBuilder = stopBuilder; self.deliver = deliver
    }
}

/// Reads the comments, checks them, then moves the card and posts the comment in one write. Nothing is retried by
/// itself: when no answer came back, the user looks at the card, and a second try on a card already Done is refused,
/// so the comment is never posted twice.
public func performMarkDelivered(_ decision: Decision, reason: String, now: Date, timeZone: TimeZone = .current,
                                 steps: DeliveredSteps) async -> Result<String, SendBackProblem> {
    guard decision.canMarkDelivered else { return .failure(SendBackProblem(message: coreText("Only a card that waits in Needs you can be marked delivered.", table: "MarkDelivered"))) }
    if let p = deliveredReasonProblem(reason) { return .failure(SendBackProblem(message: p)) }
    guard let comments = await steps.readComments() else { return .failure(SendBackProblem(message: coreText("The card's comments could not be read, so nothing was done.", table: "MarkDelivered"))) }
    let since: String?
    switch deliveryCheck(comments: comments, shown: decision.ask, readsReplies: ![.approval, .stopped].contains(decision.card?.phase)) {
    case .refuse(let why): return .failure(SendBackProblem(message: why))
    case .go(let s): since = s
    }
    // A builder resumed by a send-back would go on with a card that is Done: it is stopped first, and confirmed stopped.
    if let p = await steps.stopBuilder() { return .failure(p) }
    let text = deliveredComment(reason: reason, at: now, timeZone: timeZone)
    let r = await steps.deliver(since, text)
    switch r.status {
    case 200: return .success(text)
    case 409: return .failure(SendBackProblem(message: coreText("The card changed since this decision was shown, so nothing was done. Look at it again.", table: "MarkDelivered")))
    case nil: return .failure(SendBackProblem(message: coreText("CherryAgent did not answer, so it is not known whether the card moved. Look at the card before you try again.", table: "MarkDelivered"), unknownOutcome: true))
    default: return .failure(SendBackProblem(message: coreText("The card was not moved to Done: %@", table: "MarkDelivered", r.error)))
    }
}

/// CF-312 F8: why a delivery waits for a send-back whose builder was already told, or nil. The builder works on the card
/// until the send-back lands, so it is not closed under it.
/// `board` is the board the card is on; `builder` the builder thread that board's dispatcher has for the card, used only for
/// a send-back saved before boards were recorded (F9).
public func deliveryWaitForSendBack(_ ledger: SendBackLedger, card: String, board: String, builder: String?) -> String? {
    guard let f = ledger.followed[card], f.progress.told, sentBackHere(f, board: board, builder: builder) else { return nil }
    return coreText("This card was already sent back to the builder. Wait until the send-back is done, or cancel it.", table: "MarkDelivered")
}

/// CF-312 F10: whether a refresh of `current` may act on a send-back entry recorded on `board`. Another board's entry is
/// left as it is; one saved before boards were recorded is followed as before.
public func sendBackEntryHere(_ board: String?, current: String) -> Bool { board.map { $0 == current } ?? true }

/// Whether a followed send-back belongs to this board: made on it, or, saved before boards were recorded, sent to this
/// board's builder thread for the card (T3 thread ids are unique).
func sentBackHere(_ s: SentBack, board: String, builder: String?) -> Bool {
    if let b = s.board { return b == board }
    guard let builder, case .builder(let thread) = s.plan.route else { return false }
    return thread == builder
}

/// `t3ctl status --thread <id> --json` after `t3ctl stop`: the builder is stopped when no run is going and nothing queued
/// can start by itself (stop holds the queue). Anything unreadable is not stopped.
/// "waiting" (an open question or approval) is stopped: t3ctl says it only when the thread has no active run.
public func builderStopped(statusJSON: String) -> Bool {
    struct S: Decodable { var state: String; var queued: Int?; var queueHeld: Bool? }
    guard let s = try? JSONDecoder().decode(S.self, from: Data(statusJSON.utf8)) else { return false }
    return s.state != "running" && ((s.queued ?? 0) == 0 || s.queueHeld == true)
}

public func builderStopArgs(t3ctl: String, thread: String) -> [String] { [t3ctl, "stop", "--thread", thread, "--reason", "Cherry Flow: card marked delivered"] }
public func builderStatusArgs(t3ctl: String, thread: String) -> [String] { [t3ctl, "status", "--thread", thread, "--json"] }

/// What a board read says about a delivery whose answer never came: true when the card is in Done, false when it is
/// elsewhere, nil while no read begun after the try has come in (the write may still have committed).
public func deliveryReconciled(list: ListKind?, readBegun: Date?, triedAt: Date) -> Bool? {
    guard let readBegun, readBegun > triedAt else { return nil }
    return list == .done
}

/// A send-back must not start on a card being marked delivered, or already marked: the builder would be told to go on
/// with a card that is Done.
public func sendBackBlocked(_ card: String, delivering: Set<String>, delivered: Set<String>) -> Bool {
    delivering.contains(card) || delivered.contains(card)
}

extension SendBackLedger {
    /// A card marked delivered: no send-back is followed or held for it any more, so nothing tells its builder to go on or
    /// moves it out of Done. Owed comments stay.
    /// Only this board's entries go (F9, F10): a followed send-back that `sentBackHere` owns, and a held one made on `board`,
    /// with the handled ask that came with either. Another board's entries under the same card id stay; so does a held one
    /// saved before boards were recorded, which drops by itself once the dispatcher stops following the card.
    public mutating func delivered(_ card: String, board: String, builder: String?) {
        var cleared = false
        if let f = followed[card], sentBackHere(f, board: board, builder: builder) { finish(card); cleared = true }
        if held[card]?.board == board { held[card] = nil; cleared = true }
        if cleared { handled[card] = nil }
        if let h = conflictHelp[card], sendBackEntryHere(h.board, current: board) { conflictHelp[card] = nil }
        if let q = questionChecks[card], sendBackEntryHere(q.board, current: board) { questionChecks[card] = nil; questionConflictSent[card] = nil }
        if let v = verifiedApprovals[card], sendBackEntryHere(v.board, current: board) { verifiedApprovals[card] = nil }
        conflictAutoSent[card] = nil
        redChecksSent[card] = nil
    }
}
