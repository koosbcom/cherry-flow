import Foundation

// Step 8, Part B (R140–R141): vault events wait in a journal in Application Support, never in the vault, so a crash or a failed
// write loses nothing. Writing them never blocks a card, a review, an answer or an approval: the app drains the journal on its own.

/// One change an event makes to a vault.
public enum VaultChange: Codable, Equatable, Sendable {
    case card(VaultCardFacts)
    case feature(VaultFeatureFacts)
    /// A line for `Decisions log.md`, with the event id it carries.
    case log(line: String, id: String)
    case index(features: [VaultIndexFeature], done: [String])
    case digest(card: String, text: String)
    /// Step 10: a note written once (Add project…'s "Project Overview.md"); an existing file is left as it is.
    case note(path: String, text: String)
}

/// Something that must reach a project's vault, with one commit message.
public struct VaultEvent: Codable, Equatable, Sendable, Identifiable {
    /// Built from domain ids, such as `CF-182/review/4`, so the same event twice is the same id.
    public var id: String
    public var project: String
    public var message: String
    public var changes: [VaultChange]
    public var at: Date
    public init(id: String, project: String, message: String, changes: [VaultChange], at: Date) {
        self.id = id; self.project = project; self.message = message; self.changes = changes; self.at = at
    }
}

public struct VaultJournal: Codable, Equatable, Sendable {
    public struct Entry: Codable, Equatable, Sendable {
        public var event: VaultEvent
        public var attempts = 0
        public var nextTry: Date?
    }
    public private(set) var pending: [Entry] = []
    /// Ids already written, newest last, at most 5,000.
    public private(set) var applied: [String] = []
    public static let quiet: TimeInterval = 2
    static let keep = 5_000

    public init() {}

    /// False when the id was already written or is already waiting.
    @discardableResult public mutating func add(_ event: VaultEvent) -> Bool {
        guard !applied.contains(event.id), !pending.contains(where: { $0.event.id == event.id }) else { return false }
        pending.append(Entry(event: event))
        return true
    }

    /// Events to write now, in the order they came: a project's events come out once it has had no new event for 2 s, and none
    /// of them overtakes an earlier one of its project that is waiting for a retry.
    public func ready(now: Date) -> [VaultEvent] {
        var blocked = Set<String>(), out: [VaultEvent] = []
        let lastAt = Dictionary(pending.map { ($0.event.project, $0.event.at) }, uniquingKeysWith: max)
        for e in pending {
            let p = e.event.project
            if blocked.contains(p) { continue }
            if let quietSince = lastAt[p], now.timeIntervalSince(quietSince) < Self.quiet { blocked.insert(p); continue }
            if let next = e.nextTry, next > now { blocked.insert(p); continue }
            out.append(e.event)
        }
        return out
    }

    public mutating func done(_ id: String) {
        pending.removeAll { $0.event.id == id }
        applied.append(id)
        if applied.count > Self.keep { applied.removeFirst(applied.count - Self.keep) }
    }

    /// Waits 2 s, doubling per failure up to 5 minutes, stretched by `jitter` (0…0.5) so vaults don't retry in step.
    public mutating func failed(_ id: String, now: Date, jitter: Double) {
        guard let i = pending.firstIndex(where: { $0.event.id == id }) else { return }
        pending[i].attempts += 1
        pending[i].nextTry = now.addingTimeInterval(Self.backoff(attempt: pending[i].attempts - 1) * (1 + max(0, min(jitter, 0.5))))
    }

    public static func backoff(attempt: Int) -> TimeInterval { min(300, 2 * pow(2, Double(max(0, min(attempt, 20))))) }

    public func pendingCount(project: String) -> Int { pending.filter { $0.event.project == project }.count }
}
