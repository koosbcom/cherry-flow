import Foundation

private let linkPattern = try! NSRegularExpression(pattern: #"https?://[^\s<>"'()\[\]{}]+"#, options: [.caseInsensitive])

/// Each link in the text with its range, its trailing punctuation left out ("see https://a.com." is https://a.com).
private func linkMatches(_ text: String) -> [(range: Range<String.Index>, link: String)] {
    let ns = text as NSString
    return linkPattern.matches(in: text, range: NSRange(location: 0, length: ns.length)).compactMap { m in
        var link = ns.substring(with: m.range)
        while let last = link.last, ".,;:!?".contains(last) { link.removeLast() }
        guard let start = Range(m.range, in: text)?.lowerBound, let end = text.index(start, offsetBy: link.count, limitedBy: text.endIndex) else { return nil }
        return (start..<end, link)
    }
}

/// The http and https links in a description, in order, once each.
public func linksIn(_ text: String) -> [String] {
    var seen = Set<String>()
    return linkMatches(text).map(\.link).filter { seen.insert($0).inserted }
}

/// The text without that link, wherever it appears, with the spaces it leaves tidied away.
public func removingLink(_ link: String, from text: String) -> String {
    var out = text
    for m in linkMatches(text).reversed() where m.link == link { out.removeSubrange(m.range) }
    return out.components(separatedBy: "\n").map { line in
        line.split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ")
    }.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
}

/// The text with a dropped link on a line of its own, unless it is there already.
public func addingLink(_ link: String, to text: String) -> String {
    if linksIn(text).contains(link) { return text }
    let kept = text.trimmingCharacters(in: .whitespacesAndNewlines)
    return kept.isEmpty ? link : kept + "\n" + link
}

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
    /// The links go to the interviewer as attachments; they are the ones in the text.
    public var links: [String] { linksIn(text) }
    public var ready: Bool { !project.isEmpty && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    public var isEmpty: Bool { text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && files.isEmpty }
}

/// A draft's row in the drafts menu: "Answering questions · 3h ago", "Planning", "Ready to review", "Created".
public func draftStatus(_ d: FeatureDraft, now: Date) -> String {
    let stage: String
    switch d.phase {
    case .deliverable: stage = coreText("Answering questions", table: "Feature")
    case .research, .cards, .check: stage = coreText("Planning", table: "Feature")
    case .review: stage = coreText("Ready to review", table: "Feature")
    case .created: stage = coreText("Created", table: "Feature")
    }
    let m = max(0, Int(now.timeIntervalSince(d.touchedAt) / 60))
    let ago = m < 1 ? coreText("just now", table: "Feature")
        : m < 60 ? coreText("%lldm ago", table: "Feature", m)
        : m < 48 * 60 ? coreText("%lldh ago", table: "Feature", m / 60)
        : coreText("%lldd ago", table: "Feature", m / 1440)
    return "\(stage) · \(ago)"
}
