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

/// `Label: value` lines of a note, with the dispatcher's `Builder | ` prefix, a bullet and bold around the whole line dropped.
/// The label may be bold (`**Label:**` or `**Label**:`) and may have spaces before its colon; the value is kept as written,
/// so only `bare` takes markdown off it. Labels lowercased.
private func noteLines(_ note: String) -> [(label: String, value: String)] {
    note.split(whereSeparator: \.isNewline).compactMap { raw in
        var line = String(raw)
        while let r = line.range(of: #"^\s*Builder \|\s?"#, options: .regularExpression) { line.removeSubrange(r) }
        if let r = line.range(of: #"^\s*(?:[-*]\s+)?"#, options: .regularExpression) { line.removeSubrange(r) }
        line = unwrapBold(line)
        guard let m = line.firstMatch(of: /^(?:\*\*([A-Za-z]+(?: [A-Za-z]+)?)\s*(?::\*\*|\*\*\s*:)|([A-Za-z]+(?: [A-Za-z]+)?)\s*:)(.*)$/),
              let label = m.1 ?? m.2 else { return nil }
        return (String(label).lowercased(), String(m.3).trimmingCharacters(in: .whitespaces))
    }
}

/// Trimmed, with `**…**` around all of it taken off as often as it wraps it. `**a**: **b**` stays: its inside holds `**`.
private func unwrapBold(_ value: some StringProtocol) -> String {
    var s = value.trimmingCharacters(in: .whitespaces)
    while s.count > 4, s.hasPrefix("**"), s.hasSuffix("**") {
        let inner = s.dropFirst(2).dropLast(2)
        guard !inner.contains("**") else { break }
        s = inner.trimmingCharacters(in: .whitespaces)
    }
    return s
}

/// The inside of `` `…` `` wrapping all of the value, trimmed, or nil. Code is literal, so nothing more is taken off it.
private func unwrapCode(_ value: String) -> String? {
    guard value.count > 2, value.hasPrefix("`"), value.hasSuffix("`") else { return nil }
    let inner = value.dropFirst().dropLast()
    return inner.contains("`") ? nil : inner.trimmingCharacters(in: .whitespaces)
}

/// The value with bold, then backticks, that wrap all of it taken off. A lone `*` or backtick, and single `*…*`, stay.
private func bare(_ value: some StringProtocol) -> String {
    let s = unwrapBold(value)
    return unwrapCode(s) ?? s
}

/// The whole value as `owner/repo#12@abc1234` (backticks or bold around it allowed), or nil: a cut-off SHA is not read.
private func ref(_ value: String) -> SinglePRRef? {
    guard let m = bare(value).wholeMatch(of: /([\w.-]+\/[\w.-]+)#(\d+)@([0-9a-fA-F]{7,40})/), let n = Int(m.2) else { return nil }
    return SinglePRRef(repo: String(m.1), number: n, sha: String(m.3))
}

/// `owner/repo: rest` as (repo, rest), or nil.
private func repoValue(_ value: String) -> (repo: String, rest: String)? {
    let s = unwrapBold(value)
    // `owner/repo: rest` in one code span is literal: split it, trim, take nothing more off.
    if let code = unwrapCode(s) {
        guard let m = code.wholeMatch(of: /([^\s:]+)\s*:\s*(.*)/), let repo = m.1.wholeMatch(of: /[\w.-]+\/[\w.-]+/) else { return nil }
        return (String(repo.0), m.2.trimmingCharacters(in: .whitespaces))
    }
    guard let m = s.wholeMatch(of: /([^\s:]+)\s*:\s*(.*)/),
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
