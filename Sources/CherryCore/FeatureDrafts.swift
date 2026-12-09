import Foundation

// Stubs so the failing tests compile. Replaced by the real code in the next commit.

public struct FeatureDrafts: Codable, Equatable, Sendable {
    public init() {}
    public func draft(_ id: String) -> FeatureDraft? { nil }
    public mutating func save(_ d: FeatureDraft) {}
    public mutating func remove(_ id: String) {}
    public var active: [FeatureDraft] { [] }
    public var archived: [FeatureDraft] { [] }
    public mutating func archiveStale(now: Date) -> [String] { [] }
    @discardableResult public mutating func restore(id: String, now: Date = Date()) -> Bool { false }
}

public func featureDraftsFile(folder: URL, board: String) -> URL { folder }
public func loadFeatureDrafts(from file: URL, now: Date) throws -> (drafts: FeatureDrafts, keptAside: URL?) { (FeatureDrafts(), nil) }
public func saveFeatureDrafts(_ drafts: FeatureDrafts, to file: URL) throws {}

extension FeatureDraft {
    @discardableResult public mutating func apply(_ reply: FeatureReply, revision: Int, now: Date) -> Bool { false }
    @discardableResult public mutating func answer(_ a: FeatureAnswer, now: Date) -> Bool { false }
    @discardableResult public mutating func reopen(field: DeliverableField, now: Date) -> DeliverableField? { nil }
    public var reopened: Set<DeliverableField> { [] }
    public mutating func lock(now: Date) {}
    public mutating func enough(now: Date) {}
    @discardableResult public mutating func rename(feature: String, existing: [String], now: Date = Date()) -> Bool { true }
}

public func recommendationRate(_ drafts: [FeatureDraft]) -> Double? { -1 }
