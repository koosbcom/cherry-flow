import Foundation

// Every rule here mirrors how the dispatcher reads a comment, so that the app never sends what it would skip or misread.

/// An open question, as the dispatcher has it.
public struct AnswerWindow: Codable, Equatable, Sendable {
    /// Only comments after this count.
    public var askAt: Date
    public var phaseAt: Date?
    public var resumeTo: String?
    /// How many readiness questions one answer is written to. 0 for every other kind.
    public var questions: Int
    public init(askAt: Date, phaseAt: Date? = nil, resumeTo: String? = nil, questions: Int = 0) { self.askAt = askAt; self.phaseAt = phaseAt; self.resumeTo = resumeTo; self.questions = questions }
}

/// Whether somebody will read a reply, or why not.
public enum Answerable: Equatable, Sendable { case yes(AnswerWindow), no(String) }

/// Used for what the screen offers and again right before sending, so the two cannot disagree.
public func answerable(card id: String, dispatcher: DispatcherData, comments: [TrelloComment]) -> Answerable {
    let window: AnswerWindow
    if let r = dispatcher.readiness[id] {
        window = AnswerWindow(askAt: r.askAt, questions: r.questions)
    } else if let s = dispatcher.cards[id] {
        if s.phase == .done { return .no(coreText("This task is finished, so nobody will read an answer.", table: "Decisions")) }
        if s.phase == .stopped { return .no(coreText("The dispatcher stopped working on this task, so nobody will read an answer.", table: "Decisions")) }
        if s.scopedReview { return .no(coreText("This task is under a special review. The dispatcher skips normal answers on it.", table: "Decisions")) }
        if s.phase == .approval { return .no(coreText("The dispatcher is waiting for the pull request, not for an answer.", table: "Decisions")) }
        guard s.phase == .asking, let askAt = s.askAt else { return .no(coreText("The dispatcher is not waiting for an answer right now.", table: "Decisions")) }
        window = AnswerWindow(askAt: askAt, phaseAt: s.phaseAt, resumeTo: s.resumeTo)
    } else {
        return .no(coreText("The dispatcher is not following this card, so nobody will read an answer.", table: "Decisions"))
    }
    if comments.contains(where: { $0.at > window.askAt && !looksSigned($0.text) }) { return .no(coreText("You already answered this. The dispatcher has not picked it up yet.", table: "Decisions")) }
    return .yes(window)
}

/// What JavaScript's `\s` matches.
private func isSpace(_ u: UInt16) -> Bool {
    switch u { case 9...13, 32, 0xA0, 0x1680, 0x2000...0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000, 0xFEFF: true; default: false }
}
private func trimmed(_ text: String) -> String {
    let u = Array(text.utf16)
    guard let first = u.firstIndex(where: { !isSpace($0) }), let last = u.lastIndex(where: { !isSpace($0) }) else { return "" }
    return String(decoding: u[first...last], as: UTF16.self)
}
/// Characters left once every run of spaces and line breaks becomes one space.
private func joinedLength(_ text: String) -> Int {
    let words = Array(text.utf16).split(whereSeparator: isSpace)
    return words.map(\.count).reduce(0, +) + max(0, words.count - 1)
}

/// The dispatcher takes a comment that matches `/^\s*[^|\n]{2,40} \|/` for a bot's and ignores it.
public func looksSigned(_ text: String) -> Bool {
    let u = Array(text.utf16)
    guard let bar = u.firstIndex(of: 124), bar > 0, u[bar - 1] == 32 else { return false }
    let end = bar - 1
    return (0...u.prefix(while: isSpace).count).contains { (2...40).contains(end - $0) && !u[$0..<end].contains(10) }
}

/// Why this text must not be sent, or nil. Shown on the screen, so it follows the app's language.
public func answerProblem(_ text: String, _ window: AnswerWindow) -> String? {
    let word = trimmed(text).lowercased()
    if word.isEmpty { return coreText("The answer is empty.", table: "Decisions") }
    if text.utf16.count > 16_384 { return coreText("An answer takes at most 16,384 characters.", table: "Decisions") }
    if window.resumeTo == "starting", word != "retry" { return coreText("Here the dispatcher only understands the word retry.", table: "Decisions") }
    if looksSigned(text) { return coreText("The dispatcher would take this for a message from an agent, because it starts with a few words and a bar ( | ). Write it without the bar.", table: "Decisions") }
    if word.hasPrefix("override:") { return coreText("Leave out \"override:\". The agent would get this answer twice.", table: "Decisions") }
    return nil
}

/// What an answer does here when nobody passes its text to an agent.
public func answerReach(_ window: AnswerWindow) -> String? {
    switch window.resumeTo {
    case "ci": coreText("This sends the card back to the checks. Once the dispatcher has it, Cherry Flow gives your text to the builder as an override.", table: "Decisions")
    case "waiting": coreText("Any answer makes this keep waiting. The builder will not get your text.", table: "Decisions")
    case "starting": coreText("Here the dispatcher only understands the word retry.", table: "Decisions")
    default: nil
    }
}

/// Bare retry-type answers the dispatcher accepts on their own, lowercased.
public let retryAnswers = ["retry", "re-run", "rerun", "check again"]

/// For a typed answer, or one that carries a merge conflict, on a question that resumes to the checks: the override that carries its text to the builder, since the
/// dispatcher passes such an answer's text to nobody. Nil for a button, a bare retry, or a question whose answer already reaches one.
public func overrideAfter(_ text: String, typed: Bool, window: AnswerWindow) -> String? {
    let said = trimmed(text)
    guard typed || carriesConflict(said), window.resumeTo == "ci", window.questions == 0, !said.isEmpty,
          !(retryAnswers + ["go"]).contains(said.lowercased()) else { return nil }
    return "override: " + said
}

/// Why an override would not be read now, or nil. The dispatcher reads one only while the card is building, in ci or verifying.
public func overrideProblem(card id: String, dispatcher: DispatcherData) -> String? {
    guard let s = dispatcher.cards[id] else { return coreText("The dispatcher is not following this card any more.", table: "Decisions") }
    return [.building, .ci, .verifying].contains(s.phase) ? nil : coreText("The card is not with the builder or the checks now, so the dispatcher would not read it.", table: "Decisions")
}

extension Decision {
    /// Whether to show this option. A reply nobody would read, or that would be misread, is not one.
    public func offers(_ option: DecisionOption) -> Bool {
        guard case .copyAndOpen(let text) = option.action else { return true }
        guard case .yes(let window) = answer else { return false }
        return answerProblem(text, window) == nil
    }
}

/// What will be lost on the way, for a text that can still be sent.
public func answerNotes(_ text: String, _ window: AnswerWindow, kind: DecisionKind) -> [String] {
    var notes: [String] = []
    let length = joinedLength(text)
    if window.questions > 0 {
        if window.questions > 1 { notes.append(coreText("This answer is recorded for all %lld questions.", table: "Decisions", window.questions)) }
        if length > 600 { notes.append(coreText("Only the first 600 characters are recorded. This has %@.", table: "Decisions", length.formatted())) }
        return notes
    }
    if [.retryStart, .retryAgent, .checkAgain].contains(kind) { return [] }
    let word = trimmed(text).lowercased()
    if ["retry", "re-run"].contains(where: word.hasPrefix) || word.contains(/^go(?![a-z0-9_])/) {
        notes.append(coreText("Agents that start later will not see this answer, because it begins with retry, re-run or go.", table: "Decisions"))
    } else if length > 700 {
        notes.append(coreText("Agents that start later only see the first 700 characters. This has %@.", table: "Decisions", length.formatted()))
    }
    return notes
}

/// An answer the user chose and can still take back.
public struct PendingAnswer: Codable, Equatable, Identifiable, Sendable {
    /// The Trello card id. A card has one answer on its way at most.
    public var id: String
    public var title: String
    public var text: String
    public var typed: Bool
    public var ask: TrelloComment
    public var sendAt: Date
    public var sending = false
    /// Answers given together are undone together.
    public var group: String?
    public init(id: String, title: String, text: String, typed: Bool, ask: TrelloComment, sendAt: Date) { self.id = id; self.title = title; self.text = text; self.typed = typed; self.ask = ask; self.sendAt = sendAt }
}

/// Answers on their way. The undo is a delay: nothing leaves this Mac before `begin` hands an answer over, and it does that once.
public struct Outbox: Codable, Equatable, Sendable {
    public static let delay: TimeInterval = 5
    public private(set) var items: [PendingAnswer] = []
    public init() {}

    /// False if this card already has an answer on its way.
    public mutating func add(card: String, title: String, text: String, typed: Bool, ask: TrelloComment, now: Date) -> Bool {
        guard !items.contains(where: { $0.id == card }) else { return false }
        items.append(PendingAnswer(id: card, title: title, text: text, typed: typed, ask: ask, sendAt: now.addingTimeInterval(Outbox.delay)))
        return true
    }
    /// The answer taken back, or nil when it is too late.
    public mutating func undo(_ id: String) -> PendingAnswer? {
        guard let i = items.firstIndex(where: { $0.id == id && !$0.sending }) else { return nil }
        return items.remove(at: i)
    }
    /// The answer to send now, or nil when it was undone, is not due or is already being sent.
    public mutating func begin(_ id: String, now: Date) -> PendingAnswer? {
        guard let i = items.firstIndex(where: { $0.id == id && !$0.sending && now >= $0.sendAt }) else { return nil }
        items[i].sending = true
        return items[i]
    }
    /// Adds the same answer for several cards and returns those it was added for.
    public mutating func addTogether(_ decisions: [(card: String, title: String, ask: TrelloComment)], text: String, group: String, now: Date) -> [String] {
        decisions.filter { d in
            guard add(card: d.card, title: d.title, text: text, typed: false, ask: d.ask, now: now) else { return false }
            items[items.count - 1].group = group
            return true
        }.map(\.card)
    }
    /// Takes back what is not being sent yet.
    public mutating func undoTogether(_ group: String) -> [PendingAnswer] {
        let back = items.filter { $0.group == group && !$0.sending }
        items.removeAll { $0.group == group && !$0.sending }
        return back
    }
    public mutating func finish(_ id: String) { items.removeAll { $0.id == id } }
}

/// What to say about an answer that was still on its way when the app quit.
public func afterQuitting(_ answer: PendingAnswer) -> String {
    answer.sending ? coreText("Cherry Flow quit while sending this answer. It may have arrived, so look at the card first.", table: "Decisions") : coreText("This answer was not sent, because Cherry Flow quit before the 5 seconds were over.", table: "Decisions")
}

/// What became of an answer that is on the card.
public enum Outcome: Equatable, Sendable {
    case waiting, pickedUp
    /// The dispatcher marks an answer as read before passing it on. If that fails, it never reads it again.
    case lost
    case stopped
}

public func outcome(card id: String, sent window: AnswerWindow, dispatcher: DispatcherData) -> Outcome {
    if window.questions > 0 { return dispatcher.readiness[id]?.askAt == window.askAt ? .waiting : .pickedUp }
    guard let s = dispatcher.cards[id] else { return .pickedUp }
    if s.phase == .stopped { return .stopped }
    guard s.phase == .asking, s.phaseAt == window.phaseAt else { return .pickedUp }
    return s.askAt == window.askAt ? .waiting : .lost
}

/// An answer on the card that the app follows until the dispatcher picks it up.
public struct FollowedAnswer: Codable, Equatable, Sendable {
    public var card: String
    public var window: AnswerWindow
    public var title: String
    public var at: Date
    public var warned = false
    public var pickedAt: Date?
    public var finished = false
    /// An override to post once the dispatcher has picked the answer up (see `overrideAfter`).
    public var followUp: String?
    public init(card: String, window: AnswerWindow, title: String, at: Date) { self.card = card; self.window = window; self.title = title; self.at = at }
    /// What to tell the user, at most once per outcome. Waiting past 3 minutes warns once and keeps following.
    public mutating func update(_ outcome: Outcome, now: Date) -> String? {
        guard !finished else { return nil }
        switch outcome {
        case .waiting:
            guard !warned, now.timeIntervalSince(at) > 180 else { return nil }
            warned = true
            return coreText("Your answer is on the card, but the dispatcher has not read it for 3 minutes. Check that it is running. Cherry Flow keeps watching.", table: "Decisions")
        case .pickedUp: finished = true; pickedAt = now; return nil
        case .lost: finished = true; return coreText("The dispatcher read your answer but could not pass it on. Check the task in T3, then answer again.", table: "Decisions")
        case .stopped: finished = true; return coreText("The dispatcher stopped this task before reading your answer.", table: "Decisions")
        }
    }
}
