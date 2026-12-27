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
    /// Reviews counted by the dispatcher (step 7; nil before it).
    public var reviews: Int?
    /// Findings with stable ids, on repos with `converge` on.
    public var ledger: [LedgerFinding]
    /// The PR's head the dispatcher last saw (step 8, for the vault's review log).
    public var head: String?
    /// The dispatcher is waiting for a review provider to become available.
    public var waitingForReviewer: Bool
    /// The PR head already sent to the most recent verifier.
    public var verifiedHead: String?

    public init(shortLink: String, repo: String? = nil, phase: Phase, phaseAt: Date? = nil, startedAt: Date? = nil, askAt: Date? = nil, doneAt: Date? = nil, builder: String? = nil, verifier: String? = nil, decider: String? = nil, pr: URL? = nil, blocked: Int = 0, business: String? = nil, resumeTo: String? = nil, scopedReview: Bool = false, reviews: Int? = nil, ledger: [LedgerFinding] = [], head: String? = nil, waitingForReviewer: Bool = false, verifiedHead: String? = nil) {
        self.shortLink = shortLink; self.repo = repo; self.phase = phase; self.phaseAt = phaseAt; self.startedAt = startedAt; self.askAt = askAt; self.doneAt = doneAt
        self.builder = builder; self.verifier = verifier; self.decider = decider; self.pr = pr; self.blocked = blocked; self.business = business
        self.resumeTo = resumeTo; self.scopedReview = scopedReview; self.reviews = reviews; self.ledger = ledger; self.head = head
        self.waitingForReviewer = waitingForReviewer
        self.verifiedHead = verifiedHead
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

public struct CloneFailure: Decodable, Equatable, Sendable {
    public let repo: String
    public let count: Int
    public let cause: String
    private let since: Double?

    var needsAttention: Bool { count >= 3 }
    var shownCause: String {
        cause.components(separatedBy: "\n").map { CoreText.current?($0, "TaskClone") ?? $0 }.joined(separator: "\n")
    }
    var attentionSince: Date? { since.map { Date(timeIntervalSince1970: $0 / 1000) } }
}

public struct DispatcherData: Equatable, Sendable {
    /// Keyed by Trello card id.
    public var cards: [String: CardState]
    public var events: [PhaseEvent]
    /// Keyed by Trello card id.
    public var readiness: [String: Readiness]
    /// Consecutive clone failures, including cards that have not started.
    public var cloneFailures: [String: CloneFailure]
    /// When the groomer last failed to start, by Trello card id (CF-594).
    public var groomFailures: [String: Date]
    /// The latest `groom:` error in events.jsonl, by the card named on the line.
    public var groomReasons: [String: String]

    public init(cards: [String: CardState] = [:], events: [PhaseEvent] = [], readiness: [String: Readiness] = [:],
                cloneFailures: [String: CloneFailure] = [:], groomFailures: [String: Date] = [:], groomReasons: [String: String] = [:]) {
        self.cards = cards
        self.events = events
        self.readiness = readiness
        self.cloneFailures = cloneFailures
        self.groomFailures = groomFailures
        self.groomReasons = groomReasons
    }
}

extension DispatcherData {
    func activeCloneFailure(for card: TrelloCard, in list: ListKind) -> CloneFailure? {
        guard list == .ready || list == .building || list == .verifying,
              let failure = cloneFailures[card.id], failure.needsAttention,
              failure.repo.caseInsensitiveCompare(repoLine(card.desc) ?? "") == .orderedSame else { return nil }
        return failure
    }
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
        struct Resume: Decodable { var to: String? }
        var shortLink: String
        var repo, phase, builder, verifier, pr, business, head, verifiedHead: String?
        var phaseAt, startedAt, askAt, doneAt: Double?
        var blocked, reviews: Int?
        var reviewerNoted, limitNoted: Bool?
        var ledger: [LedgerFinding]?
        var decision: Decision?
        var resume: Resume?
    }
    var cards: [String: Card]
}

public func loadState(_ data: Data) throws -> [String: CardState] {
    func date(_ ms: Double?) -> Date? { ms.map { Date(timeIntervalSince1970: $0 / 1000) } }
    let cards = try JSONDecoder().decode(StateFile.self, from: data).cards
    // One pull request has its own review rules. Cards that take part in it are marked by fields starting with "pi34", or only by sharing that pull request.
    let raw = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["cards"] as? [String: [String: Any]] ?? [:]
    let scoped = Set(raw.filter { $0.value.keys.contains { $0.hasPrefix("pi34") } }.keys), scopedPRs = Set(scoped.compactMap { cards[$0]?.pr })
    var found = cards.mapValues { c in
        let phase = Phase(c.phase ?? "")
        let waitingForReviewer = (phase == .ci && c.reviewerNoted == true) || (phase == .verifying && c.limitNoted == true)
        return CardState(shortLink: c.shortLink, repo: c.repo, phase: phase, phaseAt: date(c.phaseAt), startedAt: date(c.startedAt), askAt: date(c.askAt), doneAt: date(c.doneAt),
                  builder: c.builder, verifier: c.verifier, decider: c.decision?.thread, pr: c.pr.flatMap { URL(string: $0) }, blocked: c.blocked ?? 0, business: c.business,
                  resumeTo: c.resume?.to ?? "building", scopedReview: c.pr.map(scopedPRs.contains) ?? false, reviews: c.reviews, ledger: c.ledger ?? [], head: c.head,
                  waitingForReviewer: waitingForReviewer, verifiedHead: c.verifiedHead)
    }
    for id in scoped { found[id]?.scopedReview = true }
    return found
}

public func loadCloneFailures(_ data: Data) throws -> [String: CloneFailure] {
    struct File: Decodable { var cloneFailures: [String: CloneFailure]? }
    return try JSONDecoder().decode(File.self, from: data).cloneFailures ?? [:]
}

/// Only the questions that wait for the user.
public func loadReadiness(_ data: Data) throws -> [String: Readiness] {
    struct File: Decodable { struct G: Decodable { struct Q: Decodable {}; var phase: String?; var askAt: Double?; var escalated: [Q]? }; var groom: [String: G]? }
    return (try JSONDecoder().decode(File.self, from: data).groom ?? [:]).compactMapValues { g in
        guard g.phase == "escalated", let at = g.askAt else { return nil }
        return Readiness(askAt: Date(timeIntervalSince1970: at / 1000), questions: max(1, g.escalated?.count ?? 1))
    }
}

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
