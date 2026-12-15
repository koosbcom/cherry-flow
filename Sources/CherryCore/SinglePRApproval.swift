import Foundation

// CF-278: the prod card of a single PR feature (CF-275) stops on `approve single PR` with a CARD NOTE naming each repo's PR and
// head. The app reads it, answers `approve <repo>@<sha>, …` or `changes: <text>`, and reads the `Merged:` lines afterwards.
// Every line read and every answer here is machine-read, so it stays English.

/// One repo's single PR at one commit: `owner/repo#12@abc1234`.
public struct SinglePRRef: Equatable, Sendable {
    public var repo: String
    public var number: Int
    public var sha: String
    public init(repo: String, number: Int, sha: String) { self.repo = repo; self.number = number; self.sha = sha }
}

/// What the prod card asks him to approve, in the order of its lines.
public struct SinglePRAsk: Equatable, Sendable {
    public var prs: [SinglePRRef] = []
    /// Repo to true when its checks are green.
    public var checks: [String: Bool] = [:]
    /// Repo to the files that conflict with the base branch.
    public var conflicts: [String: String] = [:]
    /// Repo to its review rules, as the card read them.
    public var rules: [String: String] = [:]
    /// One `Task:` line each, without the label.
    public var tasks: [String] = []
    public init() {}
}

/// `Label: value` lines of a note, with the dispatcher's `Builder | ` prefix, bullets and markdown bold dropped. Labels lowercased.
private func noteLines(_ note: String) -> [(label: String, value: String)] {
    note.split(whereSeparator: \.isNewline).compactMap { raw in
        var line = String(raw)
        while let r = line.range(of: #"^\s*Builder \|\s?"#, options: .regularExpression) { line.removeSubrange(r) }
        guard let m = line.firstMatch(of: /^\s*(?:[-*]\s+)?\*{0,2}([A-Za-z]+(?: [A-Za-z]+)?)\*{0,2}\s*:\s*\*{0,2}\s*(.*?)\s*$/) else { return nil }
        let value = String(m.2).replacingOccurrences(of: #"\*+$"#, with: "", options: .regularExpression)
        return (String(m.1).lowercased(), value.trimmingCharacters(in: .whitespaces))
    }
}

/// `owner/repo#12@abc1234` (backticks allowed), or nil.
private func ref(_ value: String) -> SinglePRRef? {
    guard let m = value.firstMatch(of: /([\w.-]+\/[\w.-]+)#(\d+)@([0-9a-fA-F]{7,40})/), let n = Int(m.2) else { return nil }
    return SinglePRRef(repo: String(m.1), number: n, sha: String(m.3))
}

/// `owner/repo: rest` as (repo, rest), or nil.
private func repoValue(_ value: String) -> (repo: String, rest: String)? {
    let v = value.trimmingCharacters(in: CharacterSet(charactersIn: "` "))
    guard let m = v.firstMatch(of: /^`?([\w.-]+\/[\w.-]+)`?\s*:\s*(.*)$/) else { return nil }
    return (String(m.1), String(m.2).trimmingCharacters(in: CharacterSet(charactersIn: "` ")))
}

/// The approval ask of a single PR prod card, or nil when the note has no `Single PR: <owner/repo>#<n>@<sha>` line.
public func parseSinglePRAsk(_ note: String) -> SinglePRAsk? {
    var ask = SinglePRAsk()
    for (label, value) in noteLines(note) {
        switch label {
        case "single pr":
            if let r = ref(value) { ask.prs.append(r) }
        case "checks":
            if let (repo, rest) = repoValue(value) { ask.checks[repo] = rest.lowercased().hasPrefix("green") }
        case "conflict":
            if let (repo, rest) = repoValue(value) { ask.conflicts[repo] = rest }
        case "rules":
            if let (repo, rest) = repoValue(value) { ask.rules[repo] = rest }
        case "task":
            if !value.isEmpty { ask.tasks.append(value) }
        default: continue
        }
    }
    return ask.prs.isEmpty ? nil : ask
}

/// False while any repo's checks are not green or a repo conflicts with its base: GitHub's "Request changes" only blocks with a rule on.
public func canApprove(_ ask: SinglePRAsk) -> Bool {
    !ask.prs.isEmpty && ask.conflicts.isEmpty && !ask.checks.values.contains(false)
}

/// The answer that approves each PR at the head he saw: `approve owner/repo@sha, owner/repo2@sha2`.
public func singlePRApproveAnswer(_ ask: SinglePRAsk) -> String {
    "approve " + ask.prs.map { "\($0.repo)@\($0.sha)" }.joined(separator: ", ")
}

/// `changes: ` and his text on one line, or nil when he wrote nothing.
public func singlePRChangesAnswer(_ text: String) -> String? {
    let words = text.split(whereSeparator: { $0.isWhitespace })
    return words.isEmpty ? nil : "changes: " + words.joined(separator: " ")
}

/// The `Merged: <owner/repo>#<n>@<merge sha>` lines the prod card writes after merging.
public func parseMerged(_ note: String) -> [SinglePRRef] {
    noteLines(note).compactMap { $0.label == "merged" ? ref($0.value) : nil }
}
