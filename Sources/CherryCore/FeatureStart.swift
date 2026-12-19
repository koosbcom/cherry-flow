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
    /// What he typed in the question limit field (CF-479). Empty means no limit.
    public var limitText: String
    public init(id: String = UUID().uuidString, project: String = "", text: String = "", files: [FeatureFile] = [], limitText: String = "") {
        self.id = id; self.project = project; self.text = text; self.files = files; self.limitText = limitText
    }
    /// The limit he typed: nil for no limit, `.invalid` for zero, a negative number or text.
    public var limit: QuestionLimitInput { parseQuestionLimit(limitText) }
    /// The links go to the interviewer as attachments; they are the ones in the text.
    public var links: [String] { linksIn(text) }
    public var ready: Bool { !project.isEmpty && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && limit != .invalid }
    public var isEmpty: Bool { text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && files.isEmpty }
}

/// What the question limit field holds.
public enum QuestionLimitInput: Equatable, Sendable {
    case none
    case limit(Int)
    case invalid
    /// The limit to keep in the draft; nil for none, and for an invalid one, which the form refuses before it gets here.
    public var value: Int? { if case .limit(let n) = self { n } else { nil } }
}

/// Empty, or "No limit" / "Sem limite" in any case, is no limit; a whole number from 1 up is a limit; anything else is refused.
public func parseQuestionLimit(_ text: String) -> QuestionLimitInput {
    let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
    if t.isEmpty || ["no limit", "sem limite"].contains(t.lowercased()) { return .none }
    guard t.allSatisfy({ $0.isASCII && $0.isNumber }), let n = Int(t), n >= 1 else { return .invalid }
    return .limit(n)
}

/// The progress line's numbers (CF-479): this question's number and how many to expect, never more than his limit.
/// `about` is false when the limit is what caps the count, so the screen says "at most" instead of "about".
public func questionCount(_ draft: FeatureDraft) -> (n: Int, of: Int?, about: Bool) {
    let n = max(1, draft.answers.count + 1)
    let budget = draft.size?.questionBudget
    guard let limit = draft.questionLimit else { return (n, budget, true) }
    if let budget, budget < limit { return (min(n, limit), budget, true) }
    return (min(n, limit), limit, false)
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
