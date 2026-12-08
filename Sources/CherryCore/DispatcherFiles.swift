import Foundation

public struct NotImplemented: Error {}

/// Where a card is in the dispatcher's state machine.
public enum Phase: Equatable, Hashable, Sendable {
    case starting, building, ci, verifying, deciding, waiting, asking, approval, done, stopped
    case unknown(String)
}

public struct CardState: Equatable, Sendable {
    public var shortLink: String
    public var repo: String?
    public var phase: Phase
    public var phaseAt: Date?
    public var startedAt: Date?
    public var askAt: Date?
    public var doneAt: Date?
    public var builder: String?
    public var verifier: String?
    public var decider: String?
    public var pr: URL?
    public var blocked: Int

    public init(shortLink: String, repo: String? = nil, phase: Phase, phaseAt: Date? = nil, startedAt: Date? = nil, askAt: Date? = nil, doneAt: Date? = nil, builder: String? = nil, verifier: String? = nil, decider: String? = nil, pr: URL? = nil, blocked: Int = 0) {
        self.shortLink = shortLink; self.repo = repo; self.phase = phase; self.phaseAt = phaseAt; self.startedAt = startedAt; self.askAt = askAt; self.doneAt = doneAt
        self.builder = builder; self.verifier = verifier; self.decider = decider; self.pr = pr; self.blocked = blocked
    }
}

public struct PhaseEvent: Equatable, Sendable {
    public var at: Date
    public var card: String
    public var to: Phase
    public init(at: Date, card: String, to: Phase) { self.at = at; self.card = card; self.to = to }
}

public struct DispatcherData: Sendable {
    /// Keyed by Trello card id.
    public var cards: [String: CardState]
    public var events: [PhaseEvent]
    public init(cards: [String: CardState] = [:], events: [PhaseEvent] = []) { self.cards = cards; self.events = events }
}

/// A value that outlives a failed read.
public struct Source<T> {
    public var value: T?
    public var lastGood: Date?
    public var problem: String?
    public init(value: T? = nil, lastGood: Date? = nil, problem: String? = nil) { self.value = value; self.lastGood = lastGood; self.problem = problem }
}

public func loadState(_ data: Data) throws -> [String: CardState] { throw NotImplemented() }
public func loadEvents(_ data: Data) -> [PhaseEvent] { [] }
public func refreshed<T>(_ old: Source<T>, at now: Date, _ read: () throws -> T) -> Source<T> { Source() }
