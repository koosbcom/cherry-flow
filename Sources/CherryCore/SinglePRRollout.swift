import Foundation

// CF-279: turns a single-PR production rollout card's note into a structured summary for TestPanel and DeliverablesView
// (PR links, checks, conflicts, optional GitHub review status, branch rules, task summaries, and approve answer),
// binds rollout actions to the active `Dispatcher | Sergio ask:` round, validates replies via `AnswerSender`,
// and reads the post-merge `Merged:` + deploy `Pinned:` lines.

/// One labeled row displayed on the single-PR rollout approval or merged card.
public struct SinglePRRolloutLine: Equatable, Sendable {
    public var label: String
    public var value: String
    public var isProblem: Bool

    public init(label: String, value: String, isProblem: Bool = false) {
        self.label = label
        self.value = value
        self.isProblem = isProblem
    }
}

/// Everything the production rollout card needs to show an `approve single PR` decision.
public struct SinglePRRolloutView: Equatable, Sendable {
    public var prs: [SinglePRRef]
    /// Keyed by `<owner/repo>#<n>` when the note supplied a validated GitHub `PR link:`.
    public var prLinks: [String: URL]
    public var canApprove: Bool
    /// Ready-to-send `approve owner/repo@sha, …` answer, or nil whenever approval is blocked.
    public var approveAnswer: String?
    public var checks: [SinglePRRolloutLine]
    public var conflicts: [SinglePRRolloutLine]
    /// Optional GitHub review state lines (`Review: owner/repo#12 APPROVED|CHANGES_REQUESTED`), info-only for APPROVED;
    /// CHANGES_REQUESTED on a PR listed in `prs` blocks approval.
    public var reviews: [SinglePRRolloutLine]
    public var rules: [SinglePRRolloutLine]
    public var tasks: [SinglePRRolloutLine]
    public var invalid: [SinglePRRolloutLine]

    public init(
        prs: [SinglePRRef] = [],
        prLinks: [String: URL] = [:],
        canApprove: Bool = false,
        approveAnswer: String? = nil,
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

    public func link(for pr: SinglePRRef) -> URL? {
        guard pr.number > 0 else { return nil }
        return prLinks["\(pr.repo.lowercased())#\(pr.number)"]
            ?? prLinks["\(pr.repo)#\(pr.number)"]
            ?? canonicalGitHubPRURL(repo: pr.repo, number: pr.number)
    }

    /// Raw task summary strings (`Task:` lines without the label).
    public var taskSummaries: [String] { tasks.map(\.value) }
}

/// An active single-PR rollout ask bound to its `Dispatcher | Sergio ask:` comment.
public struct PendingSinglePRRollout: Equatable, Sendable {
    public var ask: TrelloComment
    public var choice: SinglePRRolloutView

    public init(ask: TrelloComment, choice: SinglePRRolloutView) {
        self.ask = ask
        self.choice = choice
    }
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
        canonicalGitHubPRURL(repo: pr.repo, number: pr.number)
    }
}

/// Result of sending a single-PR rollout answer (approval or change request) through `AnswerSender`.
public enum SinglePRRolloutSendResult: Equatable, Sendable {
    case sent(AnswerWindow)
    /// The rollout note or dispatcher ask changed before sending; fresh comments are returned so the UI can refresh.
    case changed(String, comments: [TrelloComment])
    case notSent(String)
    case unsure(String)
}

private let rolloutTable = "SinglePRRollout"

private func canonicalGitHubPRURL(repo: String, number: Int) -> URL? {
    guard number > 0, repo.wholeMatch(of: /[\w.-]+\/[\w.-]+/) != nil else { return nil }
    var c = URLComponents()
    c.scheme = "https"
    c.host = "github.com"
    c.path = "/\(repo)/pull/\(number)"
    return c.url
}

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

private struct ParsedReview: Equatable {
    var repo: String
    var number: Int?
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
    guard let tm = targetRaw.wholeMatch(of: /([\w.-]+\/[\w.-]+)(?:#(\d+))?/), !stateRaw.isEmpty else { return nil }
    let repo = String(tm.1)
    let number = tm.2.flatMap { Int($0) }
    if tm.2 != nil && number == nil { return nil }
    let firstToken = stateRaw.split(whereSeparator: { !$0.isLetter && $0 != "_" }).first.map { String($0).uppercased() } ?? ""
    return ParsedReview(repo: repo, number: number, target: targetRaw, state: stateRaw, changesRequested: firstToken == "CHANGES_REQUESTED")
}

/// True when a `Review:` line targets one of the PRs listed for approval in this rollout ask.
private func reviewApplies(_ review: ParsedReview, to prs: [SinglePRRef]) -> Bool {
    let repoLower = review.repo.lowercased()
    return prs.contains { pr in
        guard pr.repo.lowercased() == repoLower else { return false }
        if let n = review.number { return pr.number == n }
        return true
    }
}

/// Validates a `PR link:` strictly as `https://github.com/<owner>/<repo>/pull/<number>` and returns a canonical URL.
private func parsePRLink(_ value: String) -> (key: String, url: URL)? {
    let raw = bareRolloutValue(value).trimmingCharacters(in: CharacterSet(charactersIn: "<>"))
    guard let components = URLComponents(string: raw),
          components.scheme?.lowercased() == "https",
          components.host?.lowercased() == "github.com",
          components.user == nil,
          components.password == nil,
          components.port == nil,
          components.query == nil,
          components.fragment == nil,
          let m = components.path.wholeMatch(of: /\/([\w.-]+\/[\w.-]+)\/pull\/(\d+)\/?/),
          let number = Int(m.2), number > 0,
          let canonical = canonicalGitHubPRURL(repo: String(m.1), number: number) else {
        return nil
    }
    return ("\(String(m.1).lowercased())#\(number)", canonical)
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
    buildRolloutChoice(note: note, extraNotes: [])
}

/// True for a reply to the dispatcher's rollout question: `approve …`, `changes: …` or a bare retry-type answer.
private func isRolloutAnswerLine(_ text: String) -> Bool {
    let t = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    return t.hasPrefix("approve ") || t.hasPrefix("changes:") || retryAnswers.contains(t)
}

private func buildRolloutChoice(note: String, extraNotes: [String], later: [String] = []) -> SinglePRRolloutView? {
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
    guard var ask else { return nil }
    for text in later {
        var checks: [String: Bool] = [:]
        for (label, value) in rolloutNoteLines(text) {
            switch label {
            case "checks":
                if let (repo, rest) = rolloutRepoValue(value) { checks[repo] = (checks[repo] ?? true) && rest.lowercased() == "green" }
            case "conflict":
                if let (repo, rest) = rolloutRepoValue(value) { ask.conflicts[repo] = rest }
            default: break
            }
        }
        for (repo, ok) in checks { ask.checks[repo] = ok }
    }

    var prLinks: [String: URL] = [:]
    var parsedReviews: [ParsedReview] = []
    let linkAndReviewNotes = extraNotes.isEmpty ? [note] : extraNotes
    for source in linkAndReviewNotes {
        for (label, value) in rolloutNoteLines(source) {
            switch label {
            case "pr link":
                if let (key, url) = parsePRLink(value) { prLinks[key] = url }
            case "review":
                if let review = parseReviewLine(value), !parsedReviews.contains(review) {
                    parsedReviews.append(review)
                }
            default: break
            }
        }
    }

    let hasBlockingReview = parsedReviews.contains { $0.changesRequested && reviewApplies($0, to: ask.prs) }
    let approvable = CherryCore.canApprove(ask) && !hasBlockingReview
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
        SinglePRRolloutLine(
            label: reviewLabel,
            value: "\(r.target) \(r.state)",
            isProblem: r.changesRequested && reviewApplies(r, to: ask.prs)
        )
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
    return buildMergedView(merged: merged, pinned: pinned)
}

private func buildMergedView(merged: [SinglePRRef], pinned: [String]) -> SinglePRMergedView {
    let mergedLabel = coreText("Merged", table: rolloutTable)
    let deployLabel = coreText("Deploy commit", table: rolloutTable)
    return SinglePRMergedView(
        merged: merged,
        pinned: pinned,
        mergedLines: merged.map { SinglePRRolloutLine(label: mergedLabel, value: "\($0.repo)#\($0.number)@\($0.sha)") },
        pinnedLines: pinned.map { SinglePRRolloutLine(label: deployLabel, value: $0) }
    )
}

/// Reads `Merged:` and `Pinned:` across a prod card's comments (oldest first) and its kept stage note.
/// Prefers `Pinned:` from the latest deploy comments at or after `Merged:`, using `stageNote` only as fallback.
public func rolloutMerged(comments: [String], stageNote: String? = nil) -> SinglePRMergedView? {
    let firstMergeIdx = comments.indices.first(where: { !parseMerged(comments[$0]).isEmpty })
    let sourcesForMerged: [String] = firstMergeIdx.map { Array(comments[$0...]) } ?? []
    var merged: [SinglePRRef] = []
    for text in ([stageNote].compactMap { $0 } + sourcesForMerged) {
        for ref in parseMerged(text) where !merged.contains(ref) {
            merged.append(ref)
        }
    }
    guard !merged.isEmpty else { return nil }

    // Fallback to saved stageNote first, then let comments from the deploy round override per repo so newer deploys win.
    // When comments have no `Merged:` yet (e.g. stale pre-merge cache after restart), do not let pre-merge comments clobber stageNote.
    let pinSources: [String]
    if let idx = firstMergeIdx {
        pinSources = [stageNote].compactMap { $0 } + Array(comments[idx...])
    } else {
        pinSources = [stageNote].compactMap { $0 }
    }
    let pinned = parseRolloutPins(rolloutNoteLines(pinSources.joined(separator: "\n")))
    return buildMergedView(merged: merged, pinned: pinned)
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

/// Builds the persistable prod stage note carrying `Merged:`, the stage note, and one `Pinned:` line per deployed repo
/// (the latest pin from the deploy comments, or the stage note's own as a fallback), so every pin survives a restart.
public func mergedProdNote(stageNote rawNote: String, comments: [String]) -> String? {
    let trimmed = rawNote.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let merged = rolloutMerged(comments: comments, stageNote: trimmed.isEmpty ? nil : trimmed) else {
        return trimmed.isEmpty ? nil : trimmed
    }
    // The note keeps its other lines; its own `Pinned:` lines are replaced by the full, newest set.
    let body = trimmed.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).filter { raw in
        guard let line = rolloutNoteLines(String(raw)).first else { return true }
        return line.label != "pinned" && line.label != "merged"
    }.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    let lines = merged.merged.map { "Merged: \($0.repo)#\($0.number)@\($0.sha)" }
        + (body.isEmpty ? [] : [body])
        + merged.pinned.map { "Pinned: \($0)" }
    return lines.joined(separator: "\n")
}

/// True when every merged repo has a deploy `Pinned:` commit, so the final comments need no further read.
public func rolloutMergedComplete(_ view: SinglePRMergedView?) -> Bool {
    guard let view else { return false }
    let pinnedRepos = Set(view.pinned.map { String($0.split(separator: "@", maxSplits: 1).first ?? "").lowercased() })
    return Set(view.merged.map { $0.repo.lowercased() }).isSubset(of: pinnedRepos)
}

/// Combines cached comment lists for one card in chronological order, dropping exact `(at, text)` duplicates.
public func mergedCardComments(_ first: [TrelloComment], _ second: [TrelloComment]) -> [TrelloComment] {
    let combined = (first + second).enumerated().sorted {
        $0.element.at != $1.element.at ? $0.element.at < $1.element.at : $0.offset < $1.offset
    }.map(\.element)
    var out: [TrelloComment] = []
    for c in combined where !out.contains(c) {
        out.append(c)
    }
    return out
}

/// True when a dispatcher ask is asking to approve the single PR or reporting a single PR conflict
/// (and not a different decision such as `single PR changed`).
private func isDispatcherAskComment(_ comment: TrelloComment) -> Bool {
    latestAsk([comment]) != nil
}

public func isSinglePRRolloutAsk(_ text: String) -> Bool {
    let body = (latestAsk([TrelloComment(at: .distantPast, text: text)])?.text ?? text)
        .trimmingCharacters(in: .whitespacesAndNewlines)
    let firstLine = body.split(whereSeparator: \.isNewline).first.map { String($0).lowercased() } ?? ""
    if firstLine.contains("single pr changed") { return false }
    return firstLine.contains("approve single pr") || firstLine.contains("single pr conflict")
}

/// The active single-PR rollout ask bound to the card's latest `Dispatcher | Sergio ask:` comment,
/// or nil when there is no active rollout ask, the latest ask is something else (e.g. `single PR changed`),
/// the active round has no rollout note, or the card has already merged/deployed after that ask.
public func pendingRollout(comments: [TrelloComment]) -> PendingSinglePRRollout? {
    let ordered = mergedCardComments(comments, [])
    guard let askIdx = ordered.indices.last(where: { isDispatcherAskComment(ordered[$0]) }),
          let ask = latestAsk(ordered),
          isSinglePRRolloutAsk(ask.text) else {
        return nil
    }

    // Once a comment after the active ask records a merge or deploy pin, PR approval for this ask is over.
    let afterAsk = ordered[(askIdx + 1)...]
    if afterAsk.contains(where: { !parseMerged($0.text).isEmpty }) { return nil }
    if afterAsk.contains(where: { !parseRolloutPins(rolloutNoteLines($0.text)).isEmpty }) { return nil }

    // The active round starts after the last answer (`approve …` or `changes: …`) before the ask. Review, Checks and
    // other note comments never end a round.
    let lastAnswer = ordered[..<askIdx].indices.last(where: { isRolloutAnswerLine(ordered[$0].text) })
    let roundStart = lastAnswer.map { $0 + 1 } ?? 0
    let wholeRound = ordered[roundStart...].map(\.text)

    // The latest rollout note in the round, also after the ask (preferring non-Dispatcher comments).
    let noteIdx = wholeRound.indices.last(where: { !wholeRound[$0].hasPrefix("Dispatcher |") && rolloutChoice(note: wholeRound[$0]) != nil })
        ?? wholeRound.indices.last(where: { rolloutChoice(note: wholeRound[$0]) != nil })
    guard let idx = noteIdx else { return nil }
    // `Checks:` and `Conflict:` lines posted after that note win over it.
    let later = wholeRound[(idx + 1)...].filter { !$0.hasPrefix("Dispatcher |") && !isRolloutAnswerLine($0) }

    guard let choice = buildRolloutChoice(note: wholeRound[idx], extraNotes: wholeRound, later: Array(later)) else { return nil }
    return PendingSinglePRRollout(ask: ask, choice: choice)
}

/// Convenience wrapper for callers holding comment strings in chronological order (oldest first).
public func pendingRolloutChoice(comments: [String]) -> SinglePRRolloutView? {
    let wrapped = comments.enumerated().map { TrelloComment(at: Date(timeIntervalSinceReferenceDate: Double($0.offset)), text: $0.element) }
    return pendingRollout(comments: wrapped)?.choice
}

/// True when the approval answer has already been posted after the active `Dispatcher | Sergio ask:` comment.
public func rolloutApprovalSent(comments: [TrelloComment], for ask: TrelloComment, answer: String) -> Bool {
    let ordered = mergedCardComments(comments, [])
    guard let askIdx = ordered.indices.last(where: { isDispatcherAskComment(ordered[$0]) && ordered[$0].at == ask.at }) else {
        return false
    }
    let target = answer.trimmingCharacters(in: .whitespacesAndNewlines)
    return ordered[(askIdx + 1)...].contains { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) == target }
}

/// Convenience wrapper checking whether `answer` was posted after the active `Dispatcher | Sergio ask:` comment.
public func rolloutApprovalSent(comments: [String], answer: String) -> Bool {
    let wrapped = comments.enumerated().map { TrelloComment(at: Date(timeIntervalSinceReferenceDate: Double($0.offset)), text: $0.element) }
    guard let pending = pendingRollout(comments: wrapped) else { return false }
    return rolloutApprovalSent(comments: wrapped, for: pending.ask, answer: answer)
}

/// The undecided prod stage card waiting in Needs you for a single-PR deliverable,
/// even if an earlier stage (such as dev) is still pending. Returns nil when single-PR mode is off.
public func singlePRRolloutStage(for d: Deliverable) -> Stage? {
    guard d.isSinglePR,
          let prod = d.stages.last(where: { $0.kind == .prod && $0.decided == nil }),
          let card = prod.card,
          d.cards[card]?.stage == .needsYou else { return nil }
    return prod
}

/// Why a change request text would be rejected or misread by the dispatcher, or nil when valid.
public func singlePRChangesProblem(_ text: String, window: AnswerWindow) -> String? {
    guard let answer = singlePRChangesAnswer(text) else {
        return coreText("The answer is empty.", table: rolloutTable)
    }
    return answerProblem(answer, window)
}

/// Nil when `comments` still hold the shown rollout ask (and, for an approval, the exact shown summary: PRs, SHAs,
/// checks, conflicts, reviews, rules and tasks); otherwise why the answer must not be sent.
public func rolloutStillShown(_ comments: [TrelloComment], expected: PendingSinglePRRollout, requireSameChoice: Bool) -> String? {
    let changed = coreText("The single PR rollout note or question changed. Review it and confirm again.", table: rolloutTable)
    guard let current = pendingRollout(comments: comments), current.ask == expected.ask else { return changed }
    if requireSameChoice {
        guard current.choice == expected.choice, current.choice.canApprove, current.choice.approveAnswer != nil else { return changed }
    }
    return nil
}

/// Sends a single-PR rollout approval or change request using `AnswerSender`, first confirming on fresh comments
/// that the rendered ask and (for approvals) approved head SHA have not changed.
public struct SinglePRRolloutSender: Sendable {
    let reader: TrelloReader
    let writer: TrelloWriter
    let dispatcher: @Sendable () async -> DispatcherData?
    let web: AnswerSender.Web
    let pause: @Sendable (TimeInterval) async -> Void

    public init(
        reader: TrelloReader,
        writer: TrelloWriter,
        dispatcher: @escaping @Sendable () async -> DispatcherData?,
        web: @escaping AnswerSender.Web,
        pause: @escaping @Sendable (TimeInterval) async -> Void
    ) {
        self.reader = reader
        self.writer = writer
        self.dispatcher = dispatcher
        self.web = web
        self.pause = pause
    }

    /// Re-verifies the shown approval SHA and active ask on fresh Trello comments, then posts via `AnswerSender`.
    public func sendApproval(card: String, title: String, expected: PendingSinglePRRollout, now: Date = Date()) async -> SinglePRRolloutSendResult {
        guard expected.choice.canApprove, let answer = expected.choice.approveAnswer else {
            return .notSent(coreText("The single PR cannot be approved yet.", table: rolloutTable))
        }
        switch await verifyFresh(card: card, expected: expected, requireSameChoice: true) {
        case .ok: break
        case .failed(let result): return result
        }
        let item = PendingAnswer(id: card, title: title, text: answer, typed: false, ask: expected.ask, sendAt: now)
        // The comments AnswerSender reads right before posting must still show the same question and summary.
        let sender = AnswerSender(reader: reader, writer: writer, dispatcher: dispatcher, web: web, pause: pause)
        return mapResult(await sender.send(item, check: { rolloutStillShown($0, expected: expected, requireSameChoice: true) }))
    }

    /// Validates `changes: <text>` against `answerProblem`, verifies the active ask on fresh comments, then posts via `AnswerSender`.
    public func sendChanges(card: String, title: String, text: String, expected: PendingSinglePRRollout, now: Date = Date()) async -> SinglePRRolloutSendResult {
        guard let answer = singlePRChangesAnswer(text) else {
            return .notSent(coreText("The answer is empty.", table: rolloutTable))
        }
        if let problem = answerProblem(answer, AnswerWindow(askAt: expected.ask.at)) {
            return .notSent(problem)
        }
        switch await verifyFresh(card: card, expected: expected, requireSameChoice: false) {
        case .ok: break
        case .failed(let result): return result
        }
        let item = PendingAnswer(id: card, title: title, text: answer, typed: true, ask: expected.ask, sendAt: now)
        let sender = AnswerSender(reader: reader, writer: writer, dispatcher: dispatcher, web: web, pause: pause)
        return mapResult(await sender.send(item, check: { rolloutStillShown($0, expected: expected, requireSameChoice: false) }))
    }

    private enum FreshCheck { case ok, failed(SinglePRRolloutSendResult) }

    private func verifyFresh(card: String, expected: PendingSinglePRRollout, requireSameChoice: Bool) async -> FreshCheck {
        let read = await web(reader.comments(card: card))
        if read.status == 429 { return .failed(.notSent(trelloBusy)) }
        guard read.status == 200, let fresh = try? decodeComments(read.data) else {
            return .failed(.notSent(coreText("Trello did not show the comments on the card.", table: rolloutTable)))
        }
        if let why = rolloutStillShown(fresh, expected: expected, requireSameChoice: requireSameChoice) {
            return .failed(.changed(why, comments: fresh))
        }
        return .ok
    }

    private func mapResult(_ result: SendResult) -> SinglePRRolloutSendResult {
        switch result {
        case .sent(let window): .sent(window)
        case .notSent(let why): .notSent(why)
        case .unsure(let why): .unsure(why)
        }
    }
}

extension DeliverableBook {
    /// Persists or refreshes a passed single-PR prod stage's note so `Merged:` and the latest deploy `Pinned:` survive restarts.
    public mutating func keepSinglePRProdNote(_ id: String, card: String, comments: [String], stageNote rawNote: String) {
        guard let summary = mergedProdNote(stageNote: rawNote, comments: comments) else { return }
        change(id) { d in
            guard d.isSinglePR,
                  let i = d.stages.firstIndex(where: { $0.kind == .prod && $0.card == card }),
                  d.passed(d.stages[i]) else { return }
            let existing = d.stages[i].note
            if existing == summary { return }
            if existing == nil || rolloutMerged(note: existing ?? "") != rolloutMerged(note: summary) {
                d.stages[i].note = summary
            }
        }
    }
}
