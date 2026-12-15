import Foundation

// CF-279: turns a single-PR prod rollout card's note into the structured summary shown in TestPanel and Deliverables
// (PRs, checks, conflicts, optional GitHub review state, rules, per-task summaries, ready approve answer), and reads
// the post-merge `Merged:` + `Pinned:` summary. Labels go through `coreText(…, table: "SinglePRRollout")`.

/// One labeled line shown on the single-PR rollout card or after merge.
public struct SinglePRRolloutLine: Equatable, Sendable {
    public var label: String
    public var value: String
    public var isProblem: Bool
    public init(label: String, value: String, isProblem: Bool = false) {
        self.label = label; self.value = value; self.isProblem = isProblem
    }
}

/// What the rollout card shows when asking to approve the single PR (or reporting a conflict).
public struct SinglePRRolloutView: Equatable, Sendable {
    public var prs: [SinglePRRef]
    /// Explicit `PR link:` URLs keyed by `owner/repo#n`, when the note provided them.
    public var prLinks: [String: URL]
    /// True only when `canApprove` passes on the ask and no GitHub review line says `CHANGES_REQUESTED`.
    public var canApprove: Bool
    /// `approve owner/repo@sha, …` when `canApprove`, else `nil`.
    public var approveAnswer: String?
    public var checks: [SinglePRRolloutLine]
    public var conflicts: [SinglePRRolloutLine]
    /// Optional GitHub review info lines, present only when the note contains `Review:` line(s).
    public var reviews: [SinglePRRolloutLine]
    public var rules: [SinglePRRolloutLine]
    public var tasks: [SinglePRRolloutLine]
    public var invalid: [SinglePRRolloutLine]

    public init(
        prs: [SinglePRRef],
        prLinks: [String: URL] = [:],
        canApprove: Bool,
        approveAnswer: String?,
        checks: [SinglePRRolloutLine] = [],
        conflicts: [SinglePRRolloutLine] = [],
        reviews: [SinglePRRolloutLine] = [],
        rules: [SinglePRRolloutLine] = [],
        tasks: [SinglePRRolloutLine] = [],
        invalid: [SinglePRRolloutLine] = []
    ) {
        self.prs = prs
        self.prLinks = prLinks
        self.canApprove = canApprove
        self.approveAnswer = approveAnswer
        self.checks = checks
        self.conflicts = conflicts
        self.reviews = reviews
        self.rules = rules
        self.tasks = tasks
        self.invalid = invalid
    }

    /// URL of one PR: the note's `PR link:` if it matches, else the standard GitHub pull request URL.
    public func link(for pr: SinglePRRef) -> URL? {
        prLinks["\(pr.repo)#\(pr.number)"] ?? URL(string: "https://github.com/\(pr.repo)/pull/\(pr.number)")
    }

    /// Raw task summary strings (`Task:` lines without the label).
    public var taskSummaries: [String] { tasks.map(\.value) }
}

/// What the deliverable shows after the single PR is merged and deployed: `Merged:` PRs and `Pinned:` deploy commits.
public struct SinglePRMergedView: Equatable, Sendable {
    public var merged: [SinglePRRef]
    public var pinned: [String]
    public var mergedLines: [SinglePRRolloutLine]
    public var pinnedLines: [SinglePRRolloutLine]

    /// All lines in display order: `Merged:` first, then deploy commits.
    public var lines: [SinglePRRolloutLine] { mergedLines + pinnedLines }

    public init(
        merged: [SinglePRRef],
        pinned: [String],
        mergedLines: [SinglePRRolloutLine],
        pinnedLines: [SinglePRRolloutLine]
    ) {
        self.merged = merged
        self.pinned = pinned
        self.mergedLines = mergedLines
        self.pinnedLines = pinnedLines
    }

    public func link(for pr: SinglePRRef) -> URL? {
        URL(string: "https://github.com/\(pr.repo)/pull/\(pr.number)")
    }
}

private let rolloutTable = "SinglePRRollout"

private func unwrapRolloutBold(_ value: some StringProtocol) -> String {
    var s = value.trimmingCharacters(in: .whitespaces)
    while s.count > 4, s.hasPrefix("**"), s.hasSuffix("**") {
        let inner = s.dropFirst(2).dropLast(2)
        guard !inner.contains("**") else { break }
        s = inner.trimmingCharacters(in: .whitespaces)
    }
    return s
}

private func unwrapRolloutCode(_ value: String) -> String? {
    guard value.count > 2, value.hasPrefix("`"), value.hasSuffix("`") else { return nil }
    let inner = value.dropFirst().dropLast()
    return inner.contains("`") ? nil : inner.trimmingCharacters(in: .whitespaces)
}

private func bareRolloutValue(_ value: some StringProtocol) -> String {
    let s = unwrapRolloutBold(value)
    return unwrapRolloutCode(s) ?? s
}

/// `Label: value` lines of a rollout note, with `Builder | `, bullets, and paired whole-line bold dropped. Labels lowercased.
private func rolloutNoteLines(_ note: String) -> [(label: String, value: String)] {
    note.split(whereSeparator: \.isNewline).compactMap { raw in
        var line = String(raw)
        while let r = line.range(of: #"^\s*Builder \|\s?"#, options: .regularExpression) { line.removeSubrange(r) }
        if let r = line.range(of: #"^\s*(?:[-*]\s+)?"#, options: .regularExpression) { line.removeSubrange(r) }
        line = unwrapRolloutBold(line)
        guard let m = line.firstMatch(of: /^(?:\*\*([A-Za-z]+(?: [A-Za-z]+)?)\s*(?::\*\*|\*\*\s*:)|([A-Za-z]+(?: [A-Za-z]+)?)\s*:)(.*)$/),
              let label = m.1 ?? m.2 else { return nil }
        return (String(label).lowercased(), String(m.3).trimmingCharacters(in: .whitespaces))
    }
}

private func rolloutRepoValue(_ value: String) -> (repo: String, rest: String)? {
    let s = unwrapRolloutBold(value)
    if let code = unwrapRolloutCode(s) {
        guard let m = code.wholeMatch(of: /([^\s:]+)\s*:\s*(.*)/),
              let repo = m.1.wholeMatch(of: /[\w.-]+\/[\w.-]+/) else { return nil }
        return (String(repo.0), m.2.trimmingCharacters(in: .whitespaces))
    }
    guard let m = s.wholeMatch(of: /([^\s:]+)\s*:\s*(.*)/),
          let repo = bareRolloutValue(m.1).wholeMatch(of: /[\w.-]+\/[\w.-]+/) else { return nil }
    return (String(repo.0), bareRolloutValue(m.2))
}

private struct ParsedReview {
    var target: String
    var state: String
    var changesRequested: Bool
}

/// Parses `Review: owner/repo#12 APPROVED`, `Review: owner/repo#12: CHANGES_REQUESTED`, or `Review: owner/repo: APPROVED`.
private func parseReviewLine(_ value: String) -> ParsedReview? {
    let s = bareRolloutValue(value)
    guard !s.isEmpty else { return nil }
    guard let m = s.wholeMatch(of: /([^\s:]+)(?:\s*:\s*|\s+)(.+)/) else { return nil }
    let targetRaw = bareRolloutValue(m.1)
    let stateRaw = bareRolloutValue(m.2)
    guard targetRaw.wholeMatch(of: /[\w.-]+\/[\w.-]+(?:#\d+)?/) != nil, !stateRaw.isEmpty else { return nil }
    let firstToken = stateRaw.split(whereSeparator: { !$0.isLetter && $0 != "_" }).first.map { String($0).uppercased() } ?? ""
    return ParsedReview(target: targetRaw, state: stateRaw, changesRequested: firstToken == "CHANGES_REQUESTED")
}

private func parsePRLink(_ value: String) -> (key: String, url: URL)? {
    let raw = bareRolloutValue(value).trimmingCharacters(in: CharacterSet(charactersIn: "<>"))
    guard let url = URL(string: raw), let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
          let m = raw.firstMatch(of: /github\.com\/([\w.-]+\/[\w.-]+)\/pull\/(\d+)/) else { return nil }
    return ("\(m.1)#\(m.2)", url)
}

private func parseRolloutPins(_ lines: [(label: String, value: String)]) -> [String] {
    var pins: [String] = []
    for (label, value) in lines where label == "pinned" {
        let v = bareRolloutValue(value)
        guard v.wholeMatch(of: /\S+@[0-9a-fA-F]{7,40}/) != nil else { continue }
        let repo = String(v.split(separator: "@", maxSplits: 1).first ?? "").lowercased()
        if let idx = pins.firstIndex(where: { String($0.split(separator: "@", maxSplits: 1).first ?? "").lowercased() == repo }) {
            pins[idx] = v
        } else {
            pins.append(v)
        }
    }
    return pins
}

private func orderedRepos(prs: [SinglePRRef], extras: [String]) -> [String] {
    var seen: Set<String> = []
    var out: [String] = []
    for r in prs.map(\.repo) where seen.insert(r).inserted { out.append(r) }
    for r in extras.sorted() where seen.insert(r).inserted { out.append(r) }
    return out
}

/// Builds the rollout approval view from a prod card note, or nil when the note has no single-PR ask or conflict.
public func rolloutChoice(note: String) -> SinglePRRolloutView? {
    let lines = rolloutNoteLines(note)
    var ask = parseSinglePRAsk(note)
    if ask == nil {
        // A conflict note may stop before printing `Single PR:`; still show the conflict with Approve disabled.
        var fallback = SinglePRAsk()
        for (label, value) in lines {
            switch label {
            case "conflict":
                if let (repo, rest) = rolloutRepoValue(value) { fallback.conflicts[repo] = rest }
            case "checks":
                if let (repo, rest) = rolloutRepoValue(value) {
                    fallback.checks[repo] = (fallback.checks[repo] ?? true) && rest.lowercased() == "green"
                }
            case "rules":
                if let (repo, rest) = rolloutRepoValue(value) { fallback.rules[repo] = rest }
            case "task":
                if !value.isEmpty { fallback.tasks.append(value) }
            default: break
            }
        }
        guard !fallback.conflicts.isEmpty else { return nil }
        ask = fallback
    }
    guard let ask else { return nil }

    var prLinks: [String: URL] = [:]
    var parsedReviews: [ParsedReview] = []
    for (label, value) in lines {
        switch label {
        case "pr link":
            if let (key, url) = parsePRLink(value) { prLinks[key] = url }
        case "review":
            if let review = parseReviewLine(value) { parsedReviews.append(review) }
        default: break
        }
    }

    let hasChangesRequested = parsedReviews.contains(where: \.changesRequested)
    let approvable = CherryCore.canApprove(ask) && !hasChangesRequested
    let answer = approvable ? singlePRApproveAnswer(ask) : nil

    let checkLabel = coreText("Checks", table: rolloutTable)
    let greenWord = coreText("green", table: rolloutTable)
    let redWord = coreText("red", table: rolloutTable)
    let conflictLabel = coreText("Conflict", table: rolloutTable)
    let reviewLabel = coreText("Review", table: rolloutTable)
    let rulesLabel = coreText("Rules", table: rolloutTable)
    let taskLabel = coreText("Task", table: rolloutTable)
    let invalidLabel = coreText("Unreadable PR", table: rolloutTable)

    let checkLines = orderedRepos(prs: ask.prs, extras: Array(ask.checks.keys)).compactMap { repo -> SinglePRRolloutLine? in
        guard let ok = ask.checks[repo] else { return nil }
        return SinglePRRolloutLine(label: checkLabel, value: "\(repo): \(ok ? greenWord : redWord)", isProblem: !ok)
    }
    let conflictLines = orderedRepos(prs: ask.prs, extras: Array(ask.conflicts.keys)).compactMap { repo -> SinglePRRolloutLine? in
        guard let files = ask.conflicts[repo] else { return nil }
        return SinglePRRolloutLine(label: conflictLabel, value: "\(repo): \(files)", isProblem: true)
    }
    let reviewLines = parsedReviews.map { r in
        SinglePRRolloutLine(label: reviewLabel, value: "\(r.target) \(r.state)", isProblem: r.changesRequested)
    }
    let ruleLines = orderedRepos(prs: ask.prs, extras: Array(ask.rules.keys)).compactMap { repo -> SinglePRRolloutLine? in
        guard let text = ask.rules[repo] else { return nil }
        return SinglePRRolloutLine(label: rulesLabel, value: "\(repo): \(text)", isProblem: false)
    }
    let taskLines = ask.tasks.map { SinglePRRolloutLine(label: taskLabel, value: $0, isProblem: false) }
    let invalidLines = ask.invalid.map { SinglePRRolloutLine(label: invalidLabel, value: $0, isProblem: true) }

    return SinglePRRolloutView(
        prs: ask.prs,
        prLinks: prLinks,
        canApprove: approvable,
        approveAnswer: answer,
        checks: checkLines,
        conflicts: conflictLines,
        reviews: reviewLines,
        rules: ruleLines,
        tasks: taskLines,
        invalid: invalidLines
    )
}

/// Reads `Merged: <owner/repo>#<n>@<sha>` and `Pinned: <owner/repo>@<sha>` from a prod rollout note, or nil before merge.
public func rolloutMerged(note: String) -> SinglePRMergedView? {
    var merged: [SinglePRRef] = []
    for ref in parseMerged(note) where !merged.contains(ref) {
        merged.append(ref)
    }
    guard !merged.isEmpty else { return nil }
    let pinned = parseRolloutPins(rolloutNoteLines(note))
    let mergedLabel = coreText("Merged", table: rolloutTable)
    let deployLabel = coreText("Deploy commit", table: rolloutTable)
    return SinglePRMergedView(
        merged: merged,
        pinned: pinned,
        mergedLines: merged.map { SinglePRRolloutLine(label: mergedLabel, value: "\($0.repo)#\($0.number)@\($0.sha)") },
        pinnedLines: pinned.map { SinglePRRolloutLine(label: deployLabel, value: $0) }
    )
}

/// Reads `Merged:` and `Pinned:` across a prod card's comments and its kept stage note.
public func rolloutMerged(comments: [String], stageNote: String? = nil) -> SinglePRMergedView? {
    let combined = (comments + [stageNote].compactMap { $0 }).joined(separator: "\n")
    return rolloutMerged(note: combined)
}

/// Keeps any `Merged:` lines from earlier comments alongside a prod stage note so they survive app restarts.
public func withMergedLines(note: String, comments: [String]) -> String {
    guard !note.isEmpty, parseMerged(note).isEmpty else { return note }
    var merged: [SinglePRRef] = []
    for ref in parseMerged(comments.joined(separator: "\n")) where !merged.contains(ref) {
        merged.append(ref)
    }
    guard !merged.isEmpty else { return note }
    let prefix = merged.map { "Merged: \($0.repo)#\($0.number)@\($0.sha)" }.joined(separator: "\n")
    return prefix + "\n" + note
}

/// True when a dispatcher ask comment is asking to approve the single PR or reporting a single PR conflict.
public func isSinglePRRolloutAsk(_ text: String) -> Bool {
    let lower = text.lowercased()
    return lower.contains("approve single pr") || lower.contains("single pr conflict")
}

/// The active single-PR rollout ask among a prod card's comments (oldest first), or nil once merged or asking something else.
public func pendingRolloutChoice(comments: [String]) -> SinglePRRolloutView? {
    if let lastAsk = comments.last(where: { $0.lowercased().hasPrefix("dispatcher | needs you:") }),
       !isSinglePRRolloutAsk(lastAsk) {
        return nil
    }
    let candidate = comments.indices.last(where: { !comments[$0].lowercased().hasPrefix("dispatcher |") && rolloutChoice(note: comments[$0]) != nil })
        ?? comments.indices.last(where: { rolloutChoice(note: comments[$0]) != nil })
    guard let idx = candidate else { return nil }
    // Once a comment at or after the ask records a merge, or a later comment pins the deploy, PR approval is over.
    if comments[idx...].contains(where: { !parseMerged($0).isEmpty }) { return nil }
    if comments[(idx + 1)...].contains(where: { !parseRolloutPins(rolloutNoteLines($0)).isEmpty }) { return nil }
    return rolloutChoice(note: comments[idx])
}

/// True when the approval answer has already been posted after the latest single-PR ask note.
public func rolloutApprovalSent(comments: [String], answer: String) -> Bool {
    guard let idx = comments.indices.last(where: { rolloutChoice(note: comments[$0]) != nil }) else { return false }
    let target = answer.trimmingCharacters(in: .whitespacesAndNewlines)
    return comments[(idx + 1)...].contains { $0.trimmingCharacters(in: .whitespacesAndNewlines) == target }
}
