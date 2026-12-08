import Foundation

/// An open question, as the dispatcher has it.
public struct AnswerWindow: Equatable, Sendable {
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

public func answerable(card id: String, dispatcher: DispatcherData, comments: [TrelloComment]) -> Answerable { .no("") }

public func looksSigned(_ text: String) -> Bool { false }

public func answerProblem(_ text: String, _ window: AnswerWindow) -> String? { nil }

public func answerNotes(_ text: String, _ window: AnswerWindow, kind: DecisionKind) -> [String] { [] }

public struct PendingAnswer: Codable, Equatable, Identifiable, Sendable {
    /// The Trello card id. A card has one answer on its way at most.
    public var id: String
    public var title: String
    public var text: String
    public var typed: Bool
    public var ask: TrelloComment
    public var sendAt: Date
    public var sending = false
    public init(id: String, title: String, text: String, typed: Bool, ask: TrelloComment, sendAt: Date) { self.id = id; self.title = title; self.text = text; self.typed = typed; self.ask = ask; self.sendAt = sendAt }
}

public struct Outbox: Codable, Equatable, Sendable {
    public static let delay: TimeInterval = 5
    public private(set) var items: [PendingAnswer] = []
    public init() {}
    public mutating func add(card: String, title: String, text: String, typed: Bool, ask: TrelloComment, now: Date) -> Bool { false }
    public mutating func undo(_ id: String) -> PendingAnswer? { nil }
    public mutating func begin(_ id: String, now: Date) -> PendingAnswer? { nil }
    public mutating func finish(_ id: String) {}
}

public func afterQuitting(_ answer: PendingAnswer) -> String { "" }

public enum Outcome: Equatable, Sendable { case waiting, pickedUp, lost, stopped }

public func outcome(card id: String, sent window: AnswerWindow, dispatcher: DispatcherData) -> Outcome { .waiting }
