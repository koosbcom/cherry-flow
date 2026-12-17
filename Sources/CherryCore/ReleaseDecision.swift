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

    /// The sha as the prompt and the notes show it.
    public var shortSha: String { String(sha.prefix(7)) }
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
    let list = commits.map { c -> String in
        let body = String(c.body.trimmingCharacters(in: .whitespacesAndNewlines).prefix(releaseBodyLimit))
        let head = "- \(c.shortSha) \(c.subject)"
        return body.isEmpty ? head : head + "\n" + body.split(separator: "\n", omittingEmptySubsequences: false).map { "  " + $0 }.joined(separator: "\n")
    }.joined(separator: "\n")
    return """
    Choose the semantic version level of the next release of \(repo). \(since)

    \(list)

    Rules:
    - Use "patch" for fixes only, "minor" for new features that break nothing, and "major" when a user must change something to keep working.
    - A commit subject with `!:` or a body with BREAKING CHANGE is at least major, whatever you choose.
    - Cite the commits that decided the level by the short sha shown above.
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
    var body = reply.trimmingCharacters(in: .whitespacesAndNewlines)
    if body.hasPrefix("```") { body = body.drop { $0 != "\n" }.trimmingCharacters(in: .whitespacesAndNewlines) }
    if body.hasSuffix("```") { body = String(body.dropLast(3)).trimmingCharacters(in: .whitespacesAndNewlines) }
    let value: Any
    do { value = try JSONSerialization.jsonObject(with: Data(body.utf8)) } catch {
        throw ReplyProblem("The reply is not valid JSON\(jsonPlace(body)). Reply with only the JSON object.")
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
    guard let cited = dict["commits"] as? [Any], !cited.isEmpty else {
        throw ReplyProblem("No commit is cited. List in commits the short shas of the commits that decided the level.")
    }
    var commits: [ReleaseCommit] = []
    for item in cited {
        let sha = (item as? String ?? "\(item)").trimmingCharacters(in: .whitespaces).lowercased()
        let matches = sha.count < 4 ? [] : range.filter { $0.sha.lowercased().hasPrefix(sha) }
        guard matches.count == 1 else {
            throw ReplyProblem("Commit \(sha) is not one of the commits listed. Cite only the short shas shown in the list.")
        }
        if !commits.contains(matches[0]) { commits.append(matches[0]) }
    }
    return ReleaseDecision(level: level, why: why, commits: commits)
}

// MARK: - Floor, tag and notes

/// The commits that say they break something: `!:` in the subject (`feat!:`, `fix(api)!:`) or BREAKING CHANGE in the body.
public func breakingCommits(_ commits: [ReleaseCommit]) -> [ReleaseCommit] {
    commits.filter { $0.subject.contains("!:") || $0.body.contains("BREAKING CHANGE") || $0.body.contains("BREAKING-CHANGE") }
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
public func nextReleaseTag(tags: [String], level: ReleaseLevel) -> String {
    let versions = tags.compactMap { tag -> (tag: String, version: SemVer, core: [Int])? in
        guard let v = SemVer(tag) else { return nil }
        let core = v.core.compactMap { Int($0) }
        return core.count == 3 ? (tag, v, core) : nil
    }
    // Ties (v1.0.0 and 1.0.0) go to the tag with the `v`, so the choice does not depend on list order.
    guard let highest = versions.max(by: { $0.version != $1.version ? $0.version < $1.version : $0.tag < $1.tag }) else {
        return level == .major ? "v1.0.0" : "v0.1.0"
    }
    let prefix = highest.tag.first.map { $0 == "v" || $0 == "V" ? String($0) : "" } ?? ""
    var (a, b, c) = (highest.core[0], highest.core[1], highest.core[2])
    switch level {
    case .major: (a, b, c) = (a + 1, 0, 0)
    case .minor: (b, c) = (b + 1, 0)
    case .patch: c += 1
    }
    return "\(prefix)\(a).\(b).\(c)"
}

/// The release notes: the level (and, when the floor raised it, what the agent chose and which commit raised it), the
/// agent's why, and the commits it cited. `range` is where the breaking commit is looked for; it defaults to the cited ones.
public func releaseNotes(decision: ReleaseDecision, floor: ReleaseLevel?, range: [ReleaseCommit]? = nil) -> String {
    let final = finalReleaseLevel(decision: decision, floor: floor)
    var level = "Level: \(final.rawValue)"
    if final != decision.level {
        let shas = breakingCommits(range ?? decision.commits).map(\.shortSha).joined(separator: ", ")
        level += shas.isEmpty
            ? " (agent chose \(decision.level.rawValue); raised by BREAKING CHANGE)"
            : " (agent chose \(decision.level.rawValue); raised by BREAKING CHANGE in \(shas))"
    }
    let cited = decision.commits.map { "- \($0.shortSha) \($0.subject)" }.joined(separator: "\n")
    return "\(level)\n\n\(decision.why)\n\nCommits:\n\(cited)\n"
}
