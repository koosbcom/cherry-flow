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
    /// `Single PR:` values that are not a whole `owner/repo#n@sha`: the ask cannot be approved while any is here.
    public var invalid: [String] = []
    public init() {}
}

/// `Label: value` lines of a note, with the dispatcher's `Builder | ` prefix and bullets dropped. The label may be bold
/// (`**Label:**` or `**Label**:`); the value is kept as written, so only `bare` takes markdown off it. Labels lowercased.
private func noteLines(_ note: String) -> [(label: String, value: String)] {
    note.split(whereSeparator: \.isNewline).compactMap { raw in
        var line = String(raw)
        while let r = line.range(of: #"^\s*Builder \|\s?"#, options: .regularExpression) { line.removeSubrange(r) }
        guard let m = line.firstMatch(of: /^\s*(?:[-*]\s+)?(?:\*\*([A-Za-z]+(?: [A-Za-z]+)?)(?::\*\*|\*\*:)|([A-Za-z]+(?: [A-Za-z]+)?):)(.*)$/),
              let label = m.1 ?? m.2 else { return nil }
        return (String(label).lowercased(), String(m.3).trimmingCharacters(in: .whitespaces))
    }
}

/// The value with markdown that wraps all of it taken off: `**x**`, `*x*` or `` `x` ``, as often as it is nested.
/// A lone `*` or backtick is part of the value and stays.
private func bare(_ value: some StringProtocol) -> String {
    var s = value.trimmingCharacters(in: .whitespaces)
    while let mark = ["**", "*", "`"].first(where: { s.count > 2 * $0.count && s.hasPrefix($0) && s.hasSuffix($0) }) {
        s = String(s.dropFirst(mark.count).dropLast(mark.count)).trimmingCharacters(in: .whitespaces)
    }
    return s
}

/// The whole value as `owner/repo#12@abc1234` (backticks or bold around it allowed), or nil: a cut-off SHA is not read.
private func ref(_ value: String) -> SinglePRRef? {
    guard let m = bare(value).wholeMatch(of: /([\w.-]+\/[\w.-]+)#(\d+)@([0-9a-fA-F]{7,40})/), let n = Int(m.2) else { return nil }
    return SinglePRRef(repo: String(m.1), number: n, sha: String(m.3))
}

/// `owner/repo: rest` as (repo, rest), or nil.
private func repoValue(_ value: String) -> (repo: String, rest: String)? {
    guard let m = value.wholeMatch(of: /([^\s:]+)\s*:\s*(.*)/),
          let repo = bare(m.1).wholeMatch(of: /[\w.-]+\/[\w.-]+/) else { return nil }
    return (String(repo.0), bare(m.2))
}

/// The approval ask of a single PR prod card, or nil when the note has no `Single PR: <owner/repo>#<n>@<sha>` line.
public func parseSinglePRAsk(_ note: String) -> SinglePRAsk? {
    var ask = SinglePRAsk()
    for (label, value) in noteLines(note) {
        switch label {
        case "single pr":
            // "Single PR: on" is the mode line of other cards, not a PR.
            if ["on", "off"].contains(bare(value).lowercased()) { continue }
            if let r = ref(value) { ask.prs.append(r) } else { ask.invalid.append(bare(value)) }
        case "checks":
            // Only a whole "green" passes, and a red seen once for a repo stays red.
            if let (repo, rest) = repoValue(value) { ask.checks[repo] = (ask.checks[repo] ?? true) && rest.lowercased() == "green" }
        case "conflict":
            if let (repo, rest) = repoValue(value) { ask.conflicts[repo] = rest }
        case "rules":
            if let (repo, rest) = repoValue(value) { ask.rules[repo] = rest }
        case "task":
            if !value.isEmpty { ask.tasks.append(value) }
        default: continue
        }
    }
    return ask.prs.isEmpty && ask.invalid.isEmpty ? nil : ask
}

/// False while any repo's checks are not green, a repo conflicts with its base or a `Single PR:` line is not a whole ref:
/// GitHub's "Request changes" only blocks with a rule on.
public func canApprove(_ ask: SinglePRAsk) -> Bool {
    !ask.prs.isEmpty && ask.invalid.isEmpty && ask.conflicts.isEmpty && !ask.checks.values.contains(false)
}

/// The answer that approves each PR at the head he saw: `approve owner/repo@sha, owner/repo2@sha2`.
public func singlePRApproveAnswer(_ ask: SinglePRAsk) -> String {
    "approve " + ask.prs.map { "\($0.repo)@\($0.sha)" }.joined(separator: ", ")
}

/// `changes: ` and his text on one line, or nil when he wrote nothing. Line breaks become one space; spaces inside a line stay.
public func singlePRChangesAnswer(_ text: String) -> String? {
    let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    return lines.isEmpty ? nil : "changes: " + lines.joined(separator: " ")
}

/// The `Merged: <owner/repo>#<n>@<merge sha>` lines the prod card writes after merging.
public func parseMerged(_ note: String) -> [SinglePRRef] {
    noteLines(note).compactMap { $0.label == "merged" ? ref($0.value) : nil }
}
