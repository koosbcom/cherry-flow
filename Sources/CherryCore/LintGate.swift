import Foundation

// CF-473: with the project's lint rule on, a card of a linted repo goes to Done only when the repo's latest `Lint:` line on
// the card is green. The app reads the PR and writes a new line for every new head or verdict; CherryAgent judges the line.

/// What the repo's lint says about one PR head.
public enum LintVerdict: Equatable, Sendable {
    case green
    case red(String)
    case waiting(String)
}

/// Check states that mean the check has not finished yet.
private let lintPending: Set<String> = ["PENDING", "EXPECTED", "QUEUED", "IN_PROGRESS", "WAITING", "REQUESTED"]

/// The verdict of the repo's CI lint check on a PR head, from the PR's `statusCheckRollup`. Only checks named as the repo's
/// `check` count, all of them must be SUCCESS. SKIPPED and NEUTRAL are red: a skipped job or path filter proves no lint ran.
public func lintGate(lint: RepoLint, checks: [TaskPRCheck]) -> LintVerdict {
    guard case .configured(_, let check?) = lint, !check.isEmpty else { return .waiting("lint has no CI check") }
    let mine = checks.filter { $0.name.caseInsensitiveCompare(check) == .orderedSame }
    guard !mine.isEmpty else { return .waiting("lint did not run on this head") }
    var waiting: String?
    for c in mine {
        let result = checkResult(c)
        if result == "SUCCESS" { continue }
        if lintPending.contains(result) { waiting = waiting ?? "check \(check) is still pending"; continue }
        switch result {
        case "": return .red("check \(check) has no conclusion")
        case "SKIPPED", "NEUTRAL": return .red("check \(check) is \(result), which does not prove lint ran")
        default: return .red("check \(check) is \(result)")
        }
    }
    return waiting.map(LintVerdict.waiting) ?? .green
}

/// A check run's status until it completes, then its conclusion; a status context's state.
private func checkResult(_ c: TaskPRCheck) -> String {
    if let status = c.status, !status.isEmpty {
        return status == "COMPLETED" ? (c.conclusion ?? "") : status
    }
    return c.state ?? ""
}

/// The line written on the card: `Lint: <owner/repo>: green @<sha>`, `red @<sha>: <why>`, `waiting @<sha>: <why>`, and for
/// a lint run by the builder outside CI, `green @<sha> (local: <command>)`. Always one line.
public func lintLine(repo: String, head: String, verdict: LintVerdict, local: String? = nil) -> String {
    let base = "Lint: \(repo): "
    switch verdict {
    case .green: return base + "green @\(head)" + (local.map { " (local: \(oneLine($0)))" } ?? "")
    case .red(let why): return base + "red @\(head): \(oneLine(why))"
    case .waiting(let why): return base + "waiting @\(head): \(oneLine(why))"
    }
}

private func oneLine(_ s: String) -> String {
    s.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: " ")
}

/// The repo's newest `Lint:` line among the comments (by date, then by order), or nil. Repos compare without case.
public func latestLint(comments: [TrelloComment], repo: String) -> (sha: String, verdict: LintVerdict, local: Bool)? {
    let ordered = comments.enumerated().sorted { ($0.element.at, $0.offset) < ($1.element.at, $1.offset) }.map(\.element)
    var found: (sha: String, verdict: LintVerdict, local: Bool)?
    for comment in ordered {
        for raw in comment.text.split(whereSeparator: \.isNewline) {
            guard let m = raw.wholeMatch(of: /\s*Lint:\s*(\S+?):\s+(green|red|waiting)\s+@([0-9A-Za-z]+)(.*)/),
                  m.1.lowercased() == repo.lowercased() else { continue }
            let rest = m.4.trimmingCharacters(in: .whitespaces)
            let local = rest.hasPrefix("(local:") && rest.hasSuffix(")")
            let why = rest.hasPrefix(":") ? String(rest.dropFirst()).trimmingCharacters(in: .whitespaces) : ""
            // Anything else after the sha is not a line this format writes.
            guard rest.isEmpty || local || rest.hasPrefix(":") else { continue }
            let verdict: LintVerdict = switch m.2 {
            case "green": local || rest.isEmpty ? .green : .red(why)
            case "red": .red(why)
            default: .waiting(why)
            }
            found = (String(m.3), verdict, local)
        }
    }
    return found
}

/// Why the card may not go to Done yet, or nil. A repo with a CI check needs a green line without `(local: …)`; a repo
/// whose lint has no CI check needs the builder's `(local: …)` green line. A repo without lint passes.
public func lintDoneProblem(repo: String, lint: RepoLint, comments: [TrelloComment]) -> String? {
    guard case .configured(let command, let rawCheck) = lint else { return nil }
    let check = rawCheck.flatMap { $0.isEmpty ? nil : $0 }
    let run = command.map { oneLine($0) }.flatMap { $0.isEmpty ? nil : $0 } ?? "<command>"
    let localProof = "comment `Lint: \(repo): green @<head sha> (local: \(run))` after it passes on the PR head"
    let lead = "Not moved to Done: the project's lint rule is on and \(repo) has lint."
    guard let latest = latestLint(comments: comments, repo: repo) else {
        if let check { return "\(lead) No Lint: line for \(repo) yet; its CI check \(check) must be green on the PR head." }
        return "\(lead) No Lint: line for \(repo) yet; its lint has no CI check, so run it and \(localProof)."
    }
    switch latest.verdict {
    case .red(let why): return "\(lead) The latest Lint: line for \(repo) is red @\(latest.sha): \(why)"
    case .waiting(let why): return "\(lead) The latest Lint: line for \(repo) is waiting @\(latest.sha): \(why)"
    case .green:
        if let check, latest.local {
            return "\(lead) The latest Lint: line for \(repo) is a local run, but its lint runs in CI as check \(check); only that check counts."
        }
        if check == nil, !latest.local {
            return "\(lead) \(repo) has no lint check in CI, so the proof is the builder's local run: \(localProof)."
        }
        return nil
    }
}

/// The name CherryAgent records as the author of a refusal comment.
public let lintGateAgentName = "lint gate"
