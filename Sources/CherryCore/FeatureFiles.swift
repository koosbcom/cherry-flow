import Foundation

// Documents attached while planning a feature. Stubs until the feature commit.

extension FeatureDraft {
    @discardableResult public mutating func attach(_ file: FeatureFile, now: Date) -> Bool { false }
    @discardableResult public mutating func detach(id: String, now: Date) -> Bool { false }
    public mutating func markSent(_ ids: [String], to role: FeatureRole, now: Date) {}
    public mutating func markUnsent(_ ids: [String], for role: FeatureRole, now: Date) {}
    public func unsent(for role: FeatureRole) -> [FeatureFile] { [] }
}

public func featureFileFolder(base: URL, draft: String) -> URL { base }
public func copyName(_ name: String, existing: Set<String>) -> String { name }
public func fileSize(_ bytes: Int64) -> String { "" }
public func parseCouldNotRead(_ text: String) -> [String] { [] }
