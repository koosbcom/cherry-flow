import Foundation

// Step 8, Part A (R130–R136): the notes Cherry Flow owns in a project's vault. Rendering is pure and deterministic, so the same
// facts give the same bytes and an unchanged note is never written again (no git churn, no "modified externally" in Obsidian).
// Everything outside the app's notes and marked blocks belongs to Sergio and his agents.

/// One verifier verdict, as a line of a card's review log.
public struct VaultReviewLine: Codable, Equatable, Sendable {
    public var round: Int
    public var head: String
    public var verdict: String
    public var open: [String], fixed: [String], new: [String]
    public init(round: Int, head: String, verdict: String, open: [String], fixed: [String], new: [String]) {
        self.round = round; self.head = head; self.verdict = verdict; self.open = open; self.fixed = fixed; self.new = new
    }
    var line: String {
        let parts = ["Round \(round)"] + (head.isEmpty ? [] : [String(head.prefix(7))]) + [verdict] + [("open", open), ("fixed", fixed), ("new", new)]
            .filter { !$0.1.isEmpty }.map { "\($0.0) \($0.1.joined(separator: ", "))" }
        return "- " + parts.joined(separator: " · ")
    }
}

/// What the app knows about a card, for its note.
public struct VaultCardFacts: Codable, Equatable, Sendable {
    public var id, project, title: String
    public var feature, repo, pr: String?
    public var phase: String
    public var created, started, done: Date?
    public var reviews: [VaultReviewLine]
    /// Lines already written ("2026-12-11 08:41 · answered: …").
    public var decisions: [String]
    public var discarded: Bool
    public init(id: String, project: String, title: String, feature: String?, repo: String?, pr: String?, phase: String,
                created: Date?, started: Date?, done: Date?, reviews: [VaultReviewLine], decisions: [String], discarded: Bool) {
        self.id = id; self.project = project; self.title = title; self.feature = feature; self.repo = repo; self.pr = pr; self.phase = phase
        self.created = created; self.started = started; self.done = done; self.reviews = reviews; self.decisions = decisions; self.discarded = discarded
    }
}

/// A stage of a deliverable, as the feature note shows it.
public struct VaultStageLine: Codable, Equatable, Sendable {
    public var kind, status: String
    public var pins: [String]
    public var link: String?
    public var at: Date?
    public var reason: String?
    public init(kind: String, status: String, pins: [String], link: String?, at: Date?, reason: String?) {
        self.kind = kind; self.status = status; self.pins = pins; self.link = link; self.at = at; self.reason = reason
    }
}

public struct VaultFeatureFacts: Codable, Equatable, Sendable {
    public var id, project, name, promise: String
    public var scenarios, outOfScope: [String]
    public var estimate: String?
    public var stages: [VaultStageLine]
    /// Card ids in plan order.
    public var cards: [String]
    public init(id: String, project: String, name: String, promise: String, scenarios: [String], outOfScope: [String], estimate: String?,
                stages: [VaultStageLine], cards: [String]) {
        self.id = id; self.project = project; self.name = name; self.promise = promise; self.scenarios = scenarios; self.outOfScope = outOfScope
        self.estimate = estimate; self.stages = stages; self.cards = cards
    }
}

public struct VaultIndexFeature: Codable, Equatable, Sendable {
    public var name, status: String
    public init(name: String, status: String) { self.name = name; self.status = status }
}

func vaultDay(_ d: Date, zone: TimeZone = .current) -> String { stamp(d, "yyyy-MM-dd", zone) }
func vaultMinute(_ d: Date, zone: TimeZone = .current) -> String { stamp(d, "yyyy-MM-dd HH:mm", zone) }
private func stamp(_ d: Date, _ format: String, _ zone: TimeZone) -> String {
    let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = zone; f.dateFormat = format
    return f.string(from: d)
}

/// Note names never carry a path separator or a character Obsidian refuses in links.
public func vaultFileName(_ name: String) -> String {
    let out = String(name.map { "/\\:".contains($0) ? "-" : $0 }.filter { !"#^[]|".contains($0) })
    return out.trimmingCharacters(in: .whitespaces).isEmpty ? "Untitled" : out.trimmingCharacters(in: .whitespaces)
}
public func featureNotePath(_ feature: String) -> String { "Features/\(vaultFileName(feature)).md" }
public func cardNotePath(_ card: String) -> String { "Cards/\(vaultFileName(card)).md" }

private func frontmatter(_ pairs: [(String, String)]) -> String { "---\n" + pairs.map { "\($0.0): \($0.1)\n" }.joined() + "---\n" }
private let rewriteLine = "_Cherry Flow rewrites this note from its own data. Write in the digest block or in your own notes; anything else here is replaced._\n"

/// The card's note. The digest block already in `existing` is kept as it is.
public func cardNote(existing: String?, facts f: VaultCardFacts, on day: Date) -> String {
    var meta = [("id", f.id), ("project", f.project), ("generated", "true"), ("generator", "cherry-flow"), ("updated", vaultDay(day))]
    if f.discarded { meta.append(("status", "discarded")) }
    var body = "# \(f.id) \(f.title)\n\n" + rewriteLine + "\n"
    if let feature = f.feature { body += "Feature: [[\(featureNotePath(feature).dropLast(3))]]\n" }
    if let repo = f.repo { body += "Repo: \(repo)\n" }
    if let pr = f.pr { body += "PR: \(pr)\n" }
    body += "Phase: \(f.phase)\n"
    for (label, d) in [("Created", f.created), ("Started", f.started), ("Done", f.done)] { if let d { body += "\(label): \(vaultMinute(d))\n" } }
    body += "\n## Review log\n\n" + (f.reviews.isEmpty ? "None yet.\n" : f.reviews.map { $0.line + "\n" }.joined())
    body += "\n## Decisions\n\n" + (f.decisions.isEmpty ? "None yet.\n" : f.decisions.map { "- \($0)\n" }.joined())
    let digest = existing.flatMap { blockContent(in: $0, name: "digest") } ?? ""
    body += "\n## Digest\n\n" + block("digest", digest)
    return frontmatter(meta) + "\n" + body
}

public func featureNote(facts f: VaultFeatureFacts, on day: Date) -> String {
    let meta = [("id", f.id), ("project", f.project), ("generated", "true"), ("generator", "cherry-flow"), ("updated", vaultDay(day))]
    var body = "# \(f.name)\n\n" + rewriteLine + "\n" + (f.promise.isEmpty ? "" : f.promise + "\n")
    if let e = f.estimate { body += "\nEstimate: \(e)\n" }
    if !f.scenarios.isEmpty { body += "\n## Scenarios\n\n" + f.scenarios.map { "- \($0)\n" }.joined() }
    if !f.outOfScope.isEmpty { body += "\n## Out of scope\n\n" + f.outOfScope.map { "- \($0)\n" }.joined() }
    if !f.stages.isEmpty {
        body += "\n## Stages\n\n" + f.stages.map { s in
            "- " + ([s.kind, s.status] + s.pins + [s.link, s.at.map { vaultMinute($0) }, s.reason].compactMap { $0 }).joined(separator: " · ") + "\n"
        }.joined()
    }
    body += "\n## Cards\n\n" + (f.cards.isEmpty ? "None yet.\n" : f.cards.map { "- [[\(cardNotePath($0).dropLast(3))]]\n" }.joined())
    return frontmatter(meta) + "\n" + body
}

/// The lines of INDEX.md's app block.
public func indexBlock(features: [VaultIndexFeature], doneCards: [String]) -> String {
    var out = "## Features\n\n" + (features.isEmpty ? "None yet.\n" : features.map { "- [[\(featureNotePath($0.name).dropLast(3))]] · \($0.status)\n" }.joined())
    out += "\n## Last cards done\n\n" + (doneCards.isEmpty ? "None yet.\n" : doneCards.prefix(20).map { "- [[\(cardNotePath($0).dropLast(3))]]\n" }.joined())
    return out.hasSuffix("\n") ? String(out.dropLast()) : out
}

private func begin(_ name: String) -> String { "<!-- cherry-flow:begin \(name) -->" }
private func end(_ name: String) -> String { "<!-- cherry-flow:end \(name) -->" }
private func block(_ name: String, _ content: String) -> String {
    begin(name) + "\n" + (content.isEmpty ? "" : content + "\n") + end(name) + "\n"
}

/// The text between one well-formed marker pair, or nil.
func blockContent(in text: String, name: String) -> String? {
    guard let b = text.range(of: begin(name) + "\n"), let e = text.range(of: end(name), range: b.upperBound..<text.endIndex),
          text.occurrences(of: begin(name)) == 1, text.occurrences(of: end(name)) == 1 else { return nil }
    let inner = String(text[b.upperBound..<e.lowerBound])
    return inner.hasSuffix("\n") ? String(inner.dropLast()) : inner
}

/// Replaces the content between `name`'s markers. With no well-formed pair (missing, half, doubled, out of order), nothing is
/// guessed at: a fresh block is appended at the end and `appended` says so, so a warning can be recorded.
public func replaceBlock(in text: String, name: String, with content: String) -> (text: String, appended: Bool) {
    if blockContent(in: text, name: name) != nil, let b = text.range(of: begin(name) + "\n"), let e = text.range(of: end(name), range: b.upperBound..<text.endIndex) {
        return (String(text[..<b.upperBound]) + (content.isEmpty ? "" : content + "\n") + String(text[e.lowerBound...]), false)
    }
    let lead = text.isEmpty ? "" : (text.hasSuffix("\n") ? "\n" : "\n\n")
    return (text + lead + block(name, content), true)
}

/// A decisions-log line; the event id rides along in an Obsidian comment so the line is never appended twice.
public func decisionLine(at: Date, card: String, what: String, text: String, id: String, zone: TimeZone = .current) -> String {
    let said = text.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
    let short = said.count > 140 ? String(said.prefix(140)) : said
    return "- \(vaultMinute(at, zone: zone)) · \(card) · \(what)" + (short.isEmpty ? "" : " — \(short)") + " %%\(id)%%"
}

/// The text with `line` added at the end, or nil when a line with that event id is already there.
public func appendLogLine(to text: String, line: String, id: String) -> String? {
    if text.contains("%%\(id)%%") { return nil }
    return text + (text.isEmpty || text.hasSuffix("\n") ? "" : "\n") + line + "\n"
}

extension String {
    fileprivate func occurrences(of needle: String) -> Int {
        var n = 0, from = startIndex
        while let r = range(of: needle, range: from..<endIndex) { n += 1; from = r.upperBound }
        return n
    }
}
