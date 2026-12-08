import Foundation

/// How far one card of a feature is.
public enum CardStage: String, Codable, Sendable {
    case done
    /// In Discarded, or archived before it was done. It does not count.
    case dropped
    case needsYou
    /// An agent works on it, or can start by itself.
    case moving
    /// Nothing happens until something else changes.
    case resting
}

/// A card as a deliverable remembers it.
public struct SeenCard: Codable, Equatable, Sendable {
    public var title: String
    public var shortLink: String
    public var stage: CardStage
    public var started: Bool
    public init(title: String, shortLink: String, stage: CardStage, started: Bool) { self.title = title; self.shortLink = shortLink; self.stage = stage; self.started = started }
}

public struct FeatureCard: Equatable, Sendable {
    public var id: String
    public var project: String
    public var feature: String?
    public var seen: SeenCard
}

public func featureCards(_ lists: [TrelloList], dispatcher: DispatcherData, repos: Set<String>? = nil, features: [String: String] = [:]) -> [FeatureCard] { [] }

public enum DeliverableStatus: String, CaseIterable, Sendable {
    case planned = "Planned", inProgress = "In progress", waitingForYou = "Waiting for you", rollingOut = "Rolling out", ready = "Ready to try", accepted = "Accepted"
}

public struct Deliverable: Codable, Equatable, Identifiable, Sendable {
    public struct Complaint: Codable, Equatable, Sendable { public var text: String; public var cards: Set<String>; public var fix: String? }
    public var id: String
    public var project: String
    public var feature: String
    public var name: String
    public var promise: String
    public var steps: String
    public var link: String
    public var rollout: String?
    public var suggested: Set<String> = []
    public var cards: [String: SeenCard] = [:]
    public var complaint: Complaint?
    public var acceptedAt: Date?
    public init(id: String = UUID().uuidString, project: String, feature: String, name: String, promise: String = "", steps: String = "", link: String = "", rollout: String? = nil) {
        self.id = id; self.project = project; self.feature = feature; self.name = name; self.promise = promise; self.steps = steps; self.link = link; self.rollout = rollout
    }
    public var status: DeliverableStatus { .inProgress }
    public var progress: (done: Int, all: Int, needYou: Int) { (0, 0, 0) }
    public var hints: [String] { [] }
    public var url: URL? { nil }
    public mutating func complete(_ s: DeliverableSuggestion) {}
}

/// Everything about deliverables on one board.
public struct DeliverableBook: Codable, Equatable, Sendable {
    public private(set) var deliverables: [Deliverable] = []
    /// Set by hand, by card id. "" means none.
    public private(set) var features: [String: String] = [:]
    public init() {}
    public mutating func setFeature(_ feature: String?, card: String) {}
    public mutating func save(_ d: Deliverable, board: [FeatureCard], dispatcher: DispatcherData) -> Bool { false }
    public mutating func remove(_ id: String) {}
    public mutating func look(_ board: [FeatureCard], dispatcher: DispatcherData) -> [Deliverable] { [] }
    public mutating func accept(_ id: String, now: Date) {}
    public mutating func reopen(_ id: String) {}
    public mutating func complain(_ id: String, _ text: String) {}
    public mutating func change(_ id: String, _ edit: (inout Deliverable) -> Void) {}
}
