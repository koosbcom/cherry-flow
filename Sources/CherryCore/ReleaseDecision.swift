import Foundation

// CF-406: which release comes next. An agent reads the commits since the last release and picks a level; Swift checks
// its reply, raises the level when a commit says it breaks something, works out the next tag and writes the notes.
// Pure: no `gh`, no network. Everything here goes to the agent or to GitHub, so it stays English (ReleaseRule.txt).

/// How far a release moves the version. Ordered, so the higher of two levels is `max`.
public enum ReleaseLevel: String, CaseIterable, Comparable, Sendable {
    case patch, minor, major

    public static func < (a: ReleaseLevel, b: ReleaseLevel) -> Bool {
        allCases.firstIndex(of: a)! < allCases.firstIndex(of: b)!
    }
}

/// One commit since the last release.
public struct ReleaseCommit: Equatable, Sendable {
    public var sha: String
    public var subject: String
    public var body: String
    public init(sha: String, subject: String, body: String) { self.sha = sha; self.subject = subject; self.body = body }

}

/// The sha of each commit as the prompt and the notes show it: 7 characters, or more where two commits in the range
/// share that prefix, so every reference names one commit.
public func releaseShortShas(_ commits: [ReleaseCommit]) -> [String] {
    commits.map { c in
        let sha = c.sha.lowercased()
        var length = min(7, sha.count)
        while length < sha.count,
              commits.contains(where: { $0.sha.lowercased() != sha && $0.sha.lowercased().hasPrefix(String(sha.prefix(length))) }) {
            length += 1
        }
        return String(sha.prefix(length))
    }
}

/// The agent's choice, checked: the level, why, and the commits it cited, taken from the range.
public struct ReleaseDecision: Equatable, Sendable {
    public var level: ReleaseLevel
    public var why: String
    public var commits: [ReleaseCommit]
    public init(level: ReleaseLevel, why: String, commits: [ReleaseCommit]) { self.level = level; self.why = why; self.commits = commits }
}

/// A `major` must say why in at least this many characters.
public let releaseMajorReasonMinimum = 20
/// How much of each commit body the prompt shows.
public let releaseBodyLimit = 300

// MARK: - Prompt

/// What the agent is asked: the commits since `previousTag`, and only the JSON back.
public func releaseLevelPrompt(repo: String, previousTag: String?, commits: [ReleaseCommit]) -> String {
    let since = previousTag.map { "The commits since \($0):" } ?? "There is no release yet. The commits so far:"
    let list = zip(commits, releaseShortShas(commits)).map { c, short -> String in
        let body = String(c.body.trimmingCharacters(in: .whitespacesAndNewlines).prefix(releaseBodyLimit))
        let head = "- \(short) \(c.subject)"
        return body.isEmpty ? head : head + "\n" + body.split(separator: "\n", omittingEmptySubsequences: false).map { "  " + $0 }.joined(separator: "\n")
    }.joined(separator: "\n")
    return """
    Choose the semantic version level of the next release of \(repo). \(since)

    \(list)

    Rules:
    - Use "patch" for fixes only, "minor" for new features that break nothing, and "major" when a user must change something to keep working.
    - A commit subject with `!:` or a body with BREAKING CHANGE is at least major, whatever you choose.
    - Cite the commits that decided the level by the short sha shown above.
    - Write "why" in English: it is published as the release notes.
    - For "major", say in "why" what breaks, in at least \(releaseMajorReasonMinimum) characters.

    Reply with only this JSON object, nothing before or after it:
    {"level":"patch|minor|major","why":"<one or two sentences>","commits":["<short sha>"]}
    """
}

// MARK: - Reading the reply

/// The agent's reply checked against the commits it was shown. A problem goes back to the agent through `retryPrompt`.
public func parseReleaseDecision(_ reply: String, range: [ReleaseCommit]) -> Result<ReleaseDecision, ReplyProblem> {
    Result { try readReleaseDecision(reply, range: range) }.mapError { $0 as? ReplyProblem ?? ReplyProblem("\($0)") }
}

private func readReleaseDecision(_ reply: String, range: [ReleaseCommit]) throws -> ReleaseDecision {
    let (level, why, cited) = try readReleaseReplyFields(reply)
    var commits: [ReleaseCommit] = []
    for item in cited {
        let sha = item.trimmingCharacters(in: .whitespaces).lowercased()
        let matches = sha.count < 4 ? [] : range.filter { $0.sha.lowercased().hasPrefix(sha) }
        guard matches.count == 1 else {
            throw ReplyProblem("Commit \(sha) is not one of the commits listed. Cite only the short shas shown in the list.")
        }
        if !commits.contains(matches[0]) { commits.append(matches[0]) }
    }
    return ReleaseDecision(level: level, why: why, commits: commits)
}

/// The reply's fields before any commit is matched: the level, the why and the cited entries as written. Every check that
/// does not need the range is here, with the same refusals.
func readReleaseReplyFields(_ reply: String) throws -> (level: ReleaseLevel, why: String, cited: [String]) {
    // A reply sent again after `retryPrompt` comes between the reply markers; read the block inside them. Only a marker on
    // a line of its own counts, so `=== REPLY ===` quoted inside a JSON string is just text.
    let lines = reply.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        .split(separator: "\n", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
    var body = lines.contains(replyStart) ? try replyBody(reply) : reply.trimmingCharacters(in: .whitespacesAndNewlines)
    // Only a whole fence is taken off: an opening line that starts with ``` and a closing ``` on a line of its own.
    // Half a fence is left to fail as JSON.
    var bodyLines = body.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    if bodyLines.count >= 2, bodyLines[0].trimmingCharacters(in: .whitespaces).hasPrefix("```"),
       bodyLines[bodyLines.count - 1].trimmingCharacters(in: .whitespaces) == "```" {
        bodyLines.removeFirst(); bodyLines.removeLast()
        body = bodyLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }
    // Strict JSON: Foundation accepts some things JSON does not (a trailing comma), so the text is scanned first. The scan
    // stops past 64 levels without a verdict, so deeper nesting is refused here; the expected reply nests two levels.
    let place = jsonPlace(body)
    let value: Any
    do {
        guard place.isEmpty, jsonDepth(body) <= releaseReplyMaxDepth else { throw ReplyProblem("") }
        value = try JSONSerialization.jsonObject(with: Data(body.utf8))
    } catch {
        throw ReplyProblem("The reply is not valid JSON\(place). Reply with only the JSON object.")
    }
    guard let dict = value as? [String: Any] else { throw ReplyProblem("The reply must be one JSON object, in braces.") }
    let levels = ReleaseLevel.allCases.map(\.rawValue).joined(separator: ", ")
    guard let raw = dict["level"] as? String else { throw ReplyProblem("The level is missing; use one of: \(levels).") }
    guard let level = ReleaseLevel(rawValue: raw.trimmingCharacters(in: .whitespaces).lowercased()) else {
        throw ReplyProblem("\"\(raw)\" is not a level; use one of: \(levels).")
    }
    let why = (dict["why"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    guard !why.isEmpty else { throw ReplyProblem("The why is empty. Say in one or two sentences why this level fits.") }
    if level == .major, why.count < releaseMajorReasonMinimum {
        throw ReplyProblem("A major release needs a reason of at least \(releaseMajorReasonMinimum) characters that says what breaks.")
    }
    guard let list = dict["commits"] as? [Any], !list.isEmpty else {
        throw ReplyProblem("No commit is cited. List in commits the short shas of the commits that decided the level.")
    }
    guard let cited = list as? [String], list.allSatisfy({ $0 is String }) else {
        throw ReplyProblem("Every entry in commits must be a short sha in quotes, as a JSON string.")
    }
    return (level, why, cited)
}

/// How deep a release reply may nest: the object, its `commits` list, and room to spare.
let releaseReplyMaxDepth = 8

/// The deepest nesting of braces and brackets outside strings.
private func jsonDepth(_ text: String) -> Int {
    var depth = 0, deepest = 0, inString = false, escaped = false
    for b in text.utf8 {
        if inString {
            if escaped { escaped = false } else if b == UInt8(ascii: "\\") { escaped = true } else if b == UInt8(ascii: "\"") { inString = false }
            continue
        }
        switch b {
        case UInt8(ascii: "\""): inString = true
        case UInt8(ascii: "{"), UInt8(ascii: "["): depth += 1; deepest = max(deepest, depth)
        case UInt8(ascii: "}"), UInt8(ascii: "]"): depth -= 1
        default: break
        }
    }
    return deepest
}

// MARK: - Floor, tag and notes

/// The commits that say they break something: `!:` in the subject (`feat!:`, `fix(api)!:`) or BREAKING CHANGE in the body.
public func breakingCommits(_ commits: [ReleaseCommit]) -> [ReleaseCommit] {
    commits.filter { $0.subject.contains("!:") || $0.body.contains("BREAKING CHANGE") }
}

/// The lowest level the commits allow, whatever the agent chose: major when one of them breaks something.
public func releaseFloor(_ commits: [ReleaseCommit]) -> ReleaseLevel? {
    breakingCommits(commits).isEmpty ? nil : .major
}

/// The level that ships: the agent's, raised to the floor.
public func finalReleaseLevel(decision: ReleaseDecision, floor: ReleaseLevel?) -> ReleaseLevel {
    max(decision.level, floor ?? decision.level)
}

/// The next tag: above the highest semver tag (never just the first one listed), keeping its `v` or its lack of one.
/// Tags that are not semver are ignored; with none left it starts at v0.1.0, or v1.0.0 for a major.
/// Numbers are added in decimal text, so a component past `Int.max` still counts and still goes up by one.
public func nextReleaseTag(tags: [String], level: ReleaseLevel) -> String {
    let versions = tags.compactMap { tag in SemVer(tag).map { (tag: tag, version: $0) } }
    // Ties (v1.0.0 and 1.0.0) go to the tag with the `v`, so the choice does not depend on list order.
    guard let highest = versions.max(by: { $0.version != $1.version ? $0.version < $1.version : $0.tag < $1.tag }) else {
        return level == .major ? "v1.0.0" : "v0.1.0"
    }
    let prefix = highest.tag.first.map { $0 == "v" || $0 == "V" ? String($0) : "" } ?? ""
    var core = highest.version.core
    switch level {
    case .major: core = [plusOne(core[0]), "0", "0"]
    case .minor: core = [core[0], plusOne(core[1]), "0"]
    case .patch: core[2] = plusOne(core[2])
    }
    return prefix + core.joined(separator: ".")
}

/// A decimal number written as digits, plus one, without an integer type's limit.
private func plusOne(_ digits: String) -> String {
    var out: [Character] = []
    var carry = true
    for d in digits.reversed() {
        guard carry, let n = d.wholeNumberValue else { out.append(d); continue }
        carry = n == 9
        out.append(Character(String((n + 1) % 10)))
    }
    if carry { out.append("1") }
    return String(out.reversed())
}

/// The release notes: the level (and, when the floor raised it, what the agent chose and which commit raised it), the
/// agent's why, and the commits it cited. `range` is every commit of the release, so a breaking commit the agent did not
/// cite is still named, with the same short sha the prompt showed.
public func releaseNotes(decision: ReleaseDecision, floor: ReleaseLevel?, range: [ReleaseCommit]) -> String {
    let shortInRange = Dictionary(zip(range.map(\.sha), releaseShortShas(range)), uniquingKeysWith: { a, _ in a })
    let shortCited = Dictionary(zip(decision.commits.map(\.sha), releaseShortShas(decision.commits)), uniquingKeysWith: { a, _ in a })
    func short(_ c: ReleaseCommit) -> String { shortInRange[c.sha] ?? shortCited[c.sha] ?? String(c.sha.prefix(7)) }
    let final = finalReleaseLevel(decision: decision, floor: floor)
    var level = "Level: \(final.rawValue)"
    if final != decision.level {
        let shas = breakingCommits(range + decision.commits.filter { !range.contains($0) }).map(short).joined(separator: ", ")
        level += shas.isEmpty
            ? " (agent chose \(decision.level.rawValue); raised by BREAKING CHANGE)"
            : " (agent chose \(decision.level.rawValue); raised by BREAKING CHANGE in \(shas))"
    }
    let cited = decision.commits.map { "- \(short($0)) \($0.subject)" }.joined(separator: "\n")
    return "\(level)\n\n\(decision.why)\n\nCommits:\n\(cited)\n"
}
