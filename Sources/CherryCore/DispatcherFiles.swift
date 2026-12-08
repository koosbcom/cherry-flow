import Foundation

/// Where a card is in the dispatcher's state machine.
public enum Phase: Equatable, Hashable, Sendable {
    case starting, building, ci, verifying, deciding, waiting, asking, approval, done, stopped
    case unknown(String)

    private static let named: [String: Phase] = [
        "starting": .starting, "building": .building, "ci": .ci, "verifying": .verifying, "deciding": .deciding,
        "waiting": .waiting, "asking": .asking, "approval": .approval, "done": .done, "stopped": .stopped,
    ]
    public init(_ name: String) { self = Phase.named[name] ?? .unknown(name) }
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
    public var business: String?
    /// Where the card goes once it is answered.
    public var resumeTo: String?
    /// A special review owns this card, and the dispatcher skips ordinary replies on it.
    public var scopedReview: Bool

    public init(shortLink: String, repo: String? = nil, phase: Phase, phaseAt: Date? = nil, startedAt: Date? = nil, askAt: Date? = nil, doneAt: Date? = nil, builder: String? = nil, verifier: String? = nil, decider: String? = nil, pr: URL? = nil, blocked: Int = 0, business: String? = nil, resumeTo: String? = nil, scopedReview: Bool = false) {
        self.shortLink = shortLink; self.repo = repo; self.phase = phase; self.phaseAt = phaseAt; self.startedAt = startedAt; self.askAt = askAt; self.doneAt = doneAt
        self.builder = builder; self.verifier = verifier; self.decider = decider; self.pr = pr; self.blocked = blocked; self.business = business
        self.resumeTo = resumeTo; self.scopedReview = scopedReview
    }
}

public struct PhaseEvent: Equatable, Sendable {
    public var at: Date
    public var card: String
    public var to: Phase
    public init(at: Date, card: String, to: Phase) { self.at = at; self.card = card; self.to = to }
}

/// Questions about a card that has not started, which the decider left to the user.
public struct Readiness: Equatable, Sendable {
    public var askAt: Date
    public var questions: Int
    public init(askAt: Date, questions: Int) { self.askAt = askAt; self.questions = questions }
}

public struct DispatcherData: Sendable {
    /// Keyed by Trello card id.
    public var cards: [String: CardState]
    public var events: [PhaseEvent]
    /// Keyed by Trello card id.
    public var readiness: [String: Readiness]
    public init(cards: [String: CardState] = [:], events: [PhaseEvent] = [], readiness: [String: Readiness] = [:]) { self.cards = cards; self.events = events; self.readiness = readiness }
}

/// A value that outlives a failed read.
public struct Source<T> {
    public var value: T?
    public var lastGood: Date?
    public var problem: String?
    public init(value: T? = nil, lastGood: Date? = nil, problem: String? = nil) { self.value = value; self.lastGood = lastGood; self.problem = problem }
}

private struct StateFile: Decodable {
    struct Card: Decodable {
        struct Decision: Decodable { var thread: String? }
        var shortLink: String
        var repo, phase, builder, verifier, pr, business: String?
        var phaseAt, startedAt, askAt, doneAt: Double?
        var blocked: Int?
        var decision: Decision?
    }
    var cards: [String: Card]
}

public func loadState(_ data: Data) throws -> [String: CardState] {
    func date(_ ms: Double?) -> Date? { ms.map { Date(timeIntervalSince1970: $0 / 1000) } }
    return try JSONDecoder().decode(StateFile.self, from: data).cards.mapValues { c in
        CardState(shortLink: c.shortLink, repo: c.repo, phase: Phase(c.phase ?? ""), phaseAt: date(c.phaseAt), startedAt: date(c.startedAt), askAt: date(c.askAt), doneAt: date(c.doneAt),
                  builder: c.builder, verifier: c.verifier, decider: c.decision?.thread, pr: c.pr.flatMap { URL(string: $0) }, blocked: c.blocked ?? 0, business: c.business)
    }
}

public func loadReadiness(_ data: Data) throws -> [String: Readiness] { [:] }

private struct EventLine: Decodable { var t, card, to: String? }

/// Phase changes only. The log also holds actions, notes and errors, and its last line may be half written.
public func loadEvents(_ data: Data) -> [PhaseEvent] {
    let decoder = JSONDecoder(), marker = Data(#""to":"#.utf8)
    return data.split(separator: UInt8(ascii: "\n")).compactMap { line in
        guard line.range(of: marker) != nil, let e = try? decoder.decode(EventLine.self, from: line),
              let t = e.t, let at = isoDate(t), let card = e.card, let to = e.to else { return nil }
        return PhaseEvent(at: at, card: card, to: Phase(to))
    }
}

public func refreshed<T>(_ old: Source<T>, at now: Date, _ read: () throws -> T) -> Source<T> {
    do { return Source(value: try read(), lastGood: now) }
    catch { return Source(value: old.value, lastGood: old.lastGood, problem: String(describing: error)) }
}
