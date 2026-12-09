import Foundation

/// The http and https links in a description, in order, once each.
public func linksIn(_ text: String) -> [String] { [] }

/// The text without that link.
public func removingLink(_ link: String, from text: String) -> String { text }

/// The text with a dropped link on a line of its own, unless it is there already.
public func addingLink(_ link: String, to text: String) -> String { text }

/// What he typed on the start screen before the interview began. Kept by the model, so Esc never loses it.
public struct FeatureStartForm: Equatable, Sendable {
    /// Made before anything is copied, so the files land in the draft's own folder.
    public var id: String
    public var project: String
    public var text: String
    public var files: [FeatureFile]
    public init(id: String = UUID().uuidString, project: String = "", text: String = "", files: [FeatureFile] = []) {
        self.id = id; self.project = project; self.text = text; self.files = files
    }
    public var links: [String] { [] }
    public var ready: Bool { false }
    public var isEmpty: Bool { false }
}

/// A draft's row in the drafts menu: "Answering questions · 3h ago".
public func draftStatus(_ d: FeatureDraft, now: Date) -> String { "" }
