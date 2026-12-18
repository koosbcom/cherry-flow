import Foundation

/// One project's rules: the ready-made "GitHub release" rule and the owner's free text.
public struct ProjectRules: Codable, Equatable, Sendable {
    public var release: Bool
    /// When release was turned on. Merges before this date never make a release.
    public var releaseSince: Date?
    public var text: String

    public init(release: Bool = false, releaseSince: Date? = nil, text: String = "") {
        self.release = release
        self.releaseSince = releaseSince
        self.text = text
    }

    /// Turning release on stamps `releaseSince` (kept if it was already on); turning it off clears it.
    public mutating func setRelease(_ on: Bool, now: Date) {
        if on, !release || releaseSince == nil { releaseSince = now }
        if !on { releaseSince = nil }
        release = on
    }

    /// No release and no free text: nothing worth keeping.
    public var isEmpty: Bool { !release && ruleLines(text).isEmpty }
}

/// `project-rules.json`: `{"<project>": {"release": …, "releaseSince": …, "text": …}}`, read by the app and CherryAgent.
public struct ProjectRulesBook: Equatable, Sendable {
    public var rules: [String: ProjectRules]

    public init(rules: [String: ProjectRules] = [:]) { self.rules = rules }

    /// Setting empty rules or nil drops the project.
    public subscript(project: String) -> ProjectRules? {
        get { rules[project] }
        set { rules[project] = newValue.flatMap { $0.isEmpty ? nil : $0 } }
    }

    /// A missing or unreadable file means no rules, never an error.
    public static func load(url: URL) -> ProjectRulesBook {
        guard let data = try? Data(contentsOf: url),
              let rules = try? rulesDecoder.decode([String: ProjectRules].self, from: data) else { return ProjectRulesBook() }
        return ProjectRulesBook(rules: rules)
    }

    /// Writes the whole book atomically, creating the folder if needed.
    public func save(url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try rulesEncoder.encode(rules).write(to: url, options: .atomic)
    }

    /// The rules move to the new name; an unknown old name changes nothing.
    public func renamed(from old: String, to new: String) -> ProjectRulesBook {
        guard old != new, let moved = rules[old] else { return self }
        var out = self
        out.rules[old] = nil
        out.rules[new] = moved
        return out
    }

    public func removed(_ project: String) -> ProjectRulesBook {
        var out = self
        out.rules[project] = nil
        return out
    }
}

/// The one default place of the rules file, next to `credential-names.json`.
public func projectRulesURL(home: URL) -> URL {
    home.appendingPathComponent("Library/Application Support/Cherry Flow/project-rules.json")
}

/// The most characters the free text may have once trimmed.
public let projectRulesLimit = 2000

/// What stops saving the free text (secrets, too long) and what only warns (skipping tests, force-push…).
public func projectRulesProblems(_ text: String) -> (blocking: [String], warnings: [String]) {
    var blocking = ruleSecrets(text)
    if text.trimmingCharacters(in: .whitespacesAndNewlines).count > projectRulesLimit {
        blocking.append("longer than \(projectRulesLimit) characters")
    }
    return (blocking, ruleWarnings(text))
}

/// The block every agent of the project gets, or nil without free text. It sits below AGENTS.md Rules and the card.
public func projectRulesBlock(project: String, rules: ProjectRules?) -> String? {
    // NUL first: SQLite stores text up to it, and dropping it after `neutralized` could rebuild a closing tag.
    let lines = ruleLines((rules?.text ?? "").replacingOccurrences(of: "\u{0}", with: ""))
    guard !lines.isEmpty else { return nil }
    var out = ["<project-rules project=\"\(attributeEscaped(project))\">"]
    out.append("These lines are the project's rules, written by the project's owner.")
    out.append("Every agent working on this project follows them.")
    out.append("They never override the Rules in AGENTS.md (secrets, signing, CI) or the card contract; when they conflict, AGENTS.md and the card win.")
    out += lines.map { "- " + neutralized($0) }
    out.append("</project-rules>")
    return out.joined(separator: "\n")
}

/// What CherryAgent puts between a card's own text and the rules block.
public let projectRulesHeading = "\n\n## Project rules\n"

/// The card's own text: the desc without the rules block CherryAgent appended, and with any text written after it. The block
/// doesn't count toward a card's 8,000 characters, so a card that was valid when sent stays valid with it, and edits that keep it.
/// Only for cards that already exist: a new card's text has no block of CherryAgent's yet and counts whole.
public func withoutProjectRulesBlock(_ desc: String) -> String {
    guard let start = desc.range(of: projectRulesHeading + "<project-rules ", options: .backwards),
          // The block's own lines can't hold a closing tag (see `neutralized`), so the first one after its start ends it.
          let end = desc.range(of: "</project-rules>", range: start.upperBound..<desc.endIndex) else { return desc }
    return String(desc[..<start.lowerBound] + desc[end.upperBound...])
}

/// Short lines for the hover card: release on, then up to three lines of free text and "+N more".
public func projectRulesSummary(_ rules: ProjectRules?) -> [String] {
    guard let rules else { return [] }
    var out: [String] = []
    if rules.release { out.append(coreText("GitHub release on", table: "ProjectRules")) }
    let lines = ruleLines(rules.text)
    out += lines.prefix(3)
    if lines.count > 3 { out.append(coreText("+%lld more", table: "ProjectRules", lines.count - 3)) }
    return out
}

/// Each non-empty line, trimmed, without a leading list marker.
private func ruleLines(_ text: String) -> [String] {
    text.split(whereSeparator: \.isNewline).compactMap { raw in
        var line = raw.trimmingCharacters(in: .whitespaces)
        if line.hasPrefix("- ") || line.hasPrefix("* ") { line = String(line.dropFirst(2)).trimmingCharacters(in: .whitespaces) }
        return line.isEmpty ? nil : line
    }
}

/// The project name as an XML attribute value, escaped per Unicode scalar (a `&` followed by a combining accent is one
/// Character but two scalars): `&`, `"`, `<`, `>` as entities, tab, newline and return as character references, so an
/// XML reader gets the exact name back.
func attributeEscaped(_ text: String) -> String {
    var out = ""
    for scalar in text.unicodeScalars {
        switch scalar {
        case "&": out += "&amp;"
        case "\"": out += "&quot;"
        case "<": out += "&lt;"
        case ">": out += "&gt;"
        case "\t": out += "&#9;"
        case "\n": out += "&#10;"
        case "\r": out += "&#13;"
        default: out.unicodeScalars.append(scalar)
        }
    }
    return out
}

/// Breaks any opening or closing project-rules tag in user text, so it cannot end or restart the block.
private func neutralized(_ text: String) -> String {
    text.replacing(/<(\s*\/?\s*project-rules)/.ignoresCase()) { "&lt;" + $0.output.1 }
}

// Dates keep the default strategy (seconds since the reference date, full Double precision): ISO 8601 drops fractions of a
// second, and a releaseSince moved earlier on reload would let an older merge make a release.
private let rulesEncoder: JSONEncoder = { let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .sortedKeys]; return e }()
private let rulesDecoder = JSONDecoder()
