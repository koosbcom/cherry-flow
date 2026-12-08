import Foundation

/// An error the dispatcher logged about itself, not about one card.
public struct DispatcherFault: Equatable, Sendable {
    public var at: Date
    public var message: String
    /// It ended the dispatcher. The others ended one round.
    public var fatal: Bool
    public init(at: Date, message: String, fatal: Bool) { self.at = at; self.message = message; self.fatal = fatal }
}

public func loadFaults(_ data: Data, since: Date) -> [DispatcherFault] { [] }

/// Everything the watcher may look at, taken at one moment. Nil means it could not be read.
public struct Observation: Sendable {
    public var now: Date
    /// When this Mac last woke or the app started. Old times mean nothing right after that.
    public var awakeSince: Date
    public var dispatcher: DispatcherData?
    public var stateSaved: Date?
    public var faults: [DispatcherFault]
    public var freeBytes: Int64?
    public var board: BoardSnapshot?
    /// T3 was read, or is known not to be reachable.
    public var t3Settled: Bool
    /// Cards with an answer on its way.
    public var answered: Set<String>
    public init(now: Date, awakeSince: Date, dispatcher: DispatcherData? = nil, stateSaved: Date? = nil, faults: [DispatcherFault] = [], freeBytes: Int64? = nil, board: BoardSnapshot? = nil, t3Settled: Bool = true, answered: Set<String> = []) {
        self.now = now; self.awakeSince = awakeSince; self.dispatcher = dispatcher; self.stateSaved = stateSaved; self.faults = faults; self.freeBytes = freeBytes; self.board = board; self.t3Settled = t3Settled; self.answered = answered
    }
}

public struct Alert: Equatable, Identifiable, Sendable {
    public enum Kind: String, Sendable { case decision, stuck, dispatcher, disk }
    public var id: String
    public var kind: Kind
    public var title: String
    public var body: String
    public var card: String?
    public var sound: Bool { kind != .stuck }
    public init(id: String, kind: Kind, title: String, body: String, card: String? = nil) { self.id = id; self.kind = kind; self.title = title; self.body = body; self.card = card }
}

/// Decides what is worth a notification, and remembers it.
public struct Watcher: Codable, Equatable, Sendable {
    public init() {}
    /// New questions whose text is not here yet.
    public var waitingForText: Bool { false }
    public mutating func look(_ o: Observation) -> (show: [Alert], remove: [String]) { ([], []) }
}
