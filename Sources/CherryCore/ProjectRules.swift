import Foundation

/// One project's ready-made rules, each off by default and
/// dated when turned on, and the owner's free text.
public struct ProjectRules: Codable, Equatable, Sendable {
    public var release: Bool
    /// When release was turned on. Merges before this date never make a release.
    public var releaseSince: Date?
    public var autoMerge: Bool
    public var autoMergeSince: Date?
    public var autoMergeFeature: Bool
    public var autoMergeFeatureSince: Date?
    public var refactor: Bool
    public var refactorSince: Date?
    public var lint: Bool
    public var lintSince: Date?
    /// The Operator answers the project's technical questions with evidence and brings only the owner's to Decisions
    /// (contract in `OperatorRuns.swift`). Off by default.
    public var `operator`: Bool
    public var operatorSince: Date?
    public var text: String

    public init(release: Bool = false, releaseSince: Date? = nil, autoMerge: Bool = false, autoMergeSince: Date? = nil,
                autoMergeFeature: Bool = false, autoMergeFeatureSince: Date? = nil,
                refactor: Bool = false, refactorSince: Date? = nil, lint: Bool = false, lintSince: Date? = nil,
                `operator`: Bool = false, operatorSince: Date? = nil, text: String = "") {
        self.release = release
        self.releaseSince = releaseSince
        self.autoMerge = autoMerge
        self.autoMergeSince = autoMergeSince
        self.autoMergeFeature = autoMergeFeature
        self.autoMergeFeatureSince = autoMergeFeatureSince
        self.refactor = refactor
        self.refactorSince = refactorSince
        self.lint = lint
        self.lintSince = lintSince
        self.operator = `operator`
        self.operatorSince = operatorSince
        self.text = text
    }

    private enum CodingKeys: String, CodingKey {
        case release, releaseSince, autoMerge, autoMergeSince, autoMergeFeature, autoMergeFeatureSince
        case refactor, refactorSince, lint, lintSince, `operator`, operatorSince, text
    }

    // Written by hand: synthesized Codable fails on a missing key, so an older file would load as an empty book and the
    // next save would wipe it. A missing key means off, no date, no text.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        release = try c.decodeIfPresent(Bool.self, forKey: .release) ?? false
        releaseSince = try c.decodeIfPresent(Date.self, forKey: .releaseSince)
        autoMerge = try c.decodeIfPresent(Bool.self, forKey: .autoMerge) ?? false
        autoMergeSince = try c.decodeIfPresent(Date.self, forKey: .autoMergeSince)
        autoMergeFeature = try c.decodeIfPresent(Bool.self, forKey: .autoMergeFeature) ?? false
        autoMergeFeatureSince = autoMergeFeature ? try c.decodeIfPresent(Date.self, forKey: .autoMergeFeatureSince) : nil
        refactor = try c.decodeIfPresent(Bool.self, forKey: .refactor) ?? false
        refactorSince = try c.decodeIfPresent(Date.self, forKey: .refactorSince)
        lint = try c.decodeIfPresent(Bool.self, forKey: .lint) ?? false
        lintSince = try c.decodeIfPresent(Date.self, forKey: .lintSince)
        `operator` = try c.decodeIfPresent(Bool.self, forKey: .operator) ?? false
        operatorSince = `operator` ? try c.decodeIfPresent(Date.self, forKey: .operatorSince) : nil
        text = try c.decodeIfPresent(String.self, forKey: .text) ?? ""
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(release, forKey: .release)
        try c.encodeIfPresent(releaseSince, forKey: .releaseSince)
        try c.encode(autoMerge, forKey: .autoMerge)
        try c.encodeIfPresent(autoMergeSince, forKey: .autoMergeSince)
        if autoMergeFeature {
            try c.encode(autoMergeFeature, forKey: .autoMergeFeature)
            try c.encodeIfPresent(autoMergeFeatureSince, forKey: .autoMergeFeatureSince)
        }
        try c.encode(refactor, forKey: .refactor)
        try c.encodeIfPresent(refactorSince, forKey: .refactorSince)
        try c.encode(lint, forKey: .lint)
        try c.encodeIfPresent(lintSince, forKey: .lintSince)
        // Always written, so the Operator kit reads `rules[project].operator === true` like the other rules.
        try c.encode(`operator`, forKey: .operator)
        try c.encodeIfPresent(operatorSince, forKey: .operatorSince)
        try c.encode(text, forKey: .text)
    }

    /// Turning release on stamps `releaseSince` (kept if it was already on); turning it off clears it.
    public mutating func setRelease(_ on: Bool, now: Date) { Self.set(on, now: now, &release, &releaseSince) }
    /// Same stamping as `setRelease`.
    public mutating func setAutoMerge(_ on: Bool, now: Date) { Self.set(on, now: now, &autoMerge, &autoMergeSince) }
    /// Same stamping as `setRelease`.
    public mutating func setAutoMergeFeature(_ on: Bool, now: Date) {
        Self.set(on, now: now, &autoMergeFeature, &autoMergeFeatureSince)
    }
    /// Same stamping as `setRelease`.
    public mutating func setRefactor(_ on: Bool, now: Date) { Self.set(on, now: now, &refactor, &refactorSince) }
    /// Same stamping as `setRelease`.
    public mutating func setLint(_ on: Bool, now: Date) { Self.set(on, now: now, &lint, &lintSince) }
    /// Same stamping as `setRelease`.
    public mutating func setOperator(_ on: Bool, now: Date) { Self.set(on, now: now, &`operator`, &operatorSince) }

    private static func set(_ on: Bool, now: Date, _ flag: inout Bool, _ since: inout Date?) {
        if on, !flag || since == nil { since = now }
        if !on { since = nil }
        flag = on
    }

    /// No rule on and no free text: nothing worth keeping.
    public var isEmpty: Bool { !release && !autoMerge && !autoMergeFeature && !refactor && !lint && !`operator`
        && ruleLines(text).isEmpty }
}

/// A rule judges only what happened at or after it was turned on: `at` is the moment of the fact it judges
/// (a merge, the end of a delivery, a card's creation).
public func ruleActive(since: Date?, at: Date) -> Bool {
    guard let since else { return false }
    return at >= since
}

/// `project-rules.json`: `{"<project>": {"release": …, "releaseSince": …, "autoMerge": …, "lint": …, "operator": …, "text": …}}`, read by the app and CherryAgent.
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

/// The line the lint rule adds to the block (CF-473): the done gate reads the `Lint:` line it asks for.
public let projectRulesLintLine = "Run the repo's lint before you finish. If the repo's lint has no CI check, comment `Lint: <owner/repo>: green @<head sha> (local: <command>)` after it passes on the PR head."

/// The block every agent of the project gets, or nil without free text and without the lint rule. It sits below AGENTS.md
/// Rules and the card.
public func projectRulesBlock(project: String, rules: ProjectRules?) -> String? {
    // NUL first: SQLite stores text up to it, and dropping it after `neutralized` could rebuild a closing tag.
    let lines = ruleLines((rules?.text ?? "").replacingOccurrences(of: "\u{0}", with: ""))
    let lint = rules?.lint == true
    guard !lines.isEmpty || lint else { return nil }
    var out = ["<project-rules project=\"\(attributeEscaped(project))\">"]
    out.append("These lines are the project's rules, written by the project's owner.")
    out.append("Every agent working on this project follows them.")
    out.append("They never override the Rules in AGENTS.md (secrets, signing, CI) or the card contract; when they conflict, AGENTS.md and the card win.")
    out += lines.map { "- " + neutralized($0) }
    if lint { out.append("- " + projectRulesLintLine) }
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

/// `text`, a new desc for a card whose desc is `current`, with the rules block `current` has. A chat agent often leaves the block
/// out, or rewrites it, when it sends a card's whole text; the rules are the project owner's, so an edit never changes them.
func keepingProjectRulesBlock(_ text: String, from current: String) -> String {
    guard let start = current.range(of: projectRulesHeading + "<project-rules ", options: .backwards),
          let end = current.range(of: "</project-rules>", range: start.upperBound..<current.endIndex) else { return text }
    let block = String(current[start.lowerBound..<end.upperBound])
    guard !text.contains(block) else { return text }
    var own = withoutProjectRulesBlock(text)
    while own.last?.isNewline == true { own.removeLast() }
    return own + block
}

/// Short lines for the hover card: one per rule that is on, then up to three lines
/// of free text and "+N more".
public func projectRulesSummary(_ rules: ProjectRules?) -> [String] {
    guard let rules else { return [] }
    var out: [String] = []
    // One line per rule that is on, before the free text; they don't count toward its three lines.
    if rules.release { out.append(coreText("GitHub release on", table: "ProjectRules")) }
    if rules.autoMerge { out.append(coreText("Auto-merge on", table: "ProjectRules")) }
    if rules.autoMergeFeature { out.append(coreText("Feature branch auto-merge on", table: "ProjectRules")) }
    if rules.refactor { out.append(coreText("Refactor after each delivery on", table: "ProjectRules")) }
    if rules.lint { out.append(coreText("Lint required on", table: "ProjectRules")) }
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
