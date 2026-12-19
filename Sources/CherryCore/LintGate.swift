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

// MARK: CF-474: the app reads the PR head and writes the line

/// One open card whose PR the app reads on a refresh.
public struct LintReadJob: Equatable, Sendable {
    public var card: String
    public var repo: String
    public var pr: Int
    public var lint: RepoLint
    public init(card: String, repo: String, pr: Int, lint: RepoLint) { self.card = card; self.repo = repo; self.pr = pr; self.lint = lint }
}

private let lintReadDir = FileManager.default.temporaryDirectory

/// The PR's current head (`headRefOid`) and the lint verdict on it, from one `gh pr view`. Nil, with no `gh` call, when the
/// repo's lint has no CI check; nil when `gh` fails or answers something unreadable, so the next refresh tries again.
public func readLintVerdict(repo: String, pr: Int, lint: RepoLint, runner: any CommandRunner) -> (head: String, verdict: LintVerdict)? {
    guard case .configured(_, let check?) = lint, !check.isEmpty else { return nil }
    struct View: Decodable { var headRefOid: String; var statusCheckRollup: [TaskPRCheck]? }
    let r = runner.run(["gh", "pr", "view", String(pr), "--repo", repo, "--json", "headRefOid,statusCheckRollup"], in: lintReadDir)
    guard r.status == 0, let view = try? JSONDecoder().decode(View.self, from: Data(r.out.utf8)) else { return nil }
    let head = view.headRefOid.trimmingCharacters(in: .whitespaces)
    guard !head.isEmpty else { return nil }
    return (head, lintGate(lint: lint, checks: view.statusCheckRollup ?? []))
}

/// The `Lint:` line to comment, or nil when the repo's latest line already says this verdict for this head. A new head always
/// gets a line, even with the same verdict, because the line is how CherryAgent learns the head. A local line never counts.
public func lintLineToWrite(comments: [TrelloComment], repo: String, head: String, verdict: LintVerdict) -> String? {
    let line = lintLine(repo: repo, head: head, verdict: verdict)
    if let latest = latestLint(comments: comments, repo: repo), !latest.local, latest.sha == head,
       lintLine(repo: repo, head: latest.sha, verdict: latest.verdict) == line { return nil }
    return line
}

/// The cards a refresh reads, in board order: outside Done and Discarded, with a PR in the card's own repo, of a project with
/// lint on, created at or after `lintSince`, whose repo is `configured` with a CI `check`. A `Lint setup:` card is skipped,
/// as CherryAgent's gate skips it; so is a card whose creation is not known.
public func lintReadJobs(tasks: [TaskItem], rules: ProjectRulesBook, book: LintBook) -> [LintReadJob] {
    var seen: Set<String> = []
    return tasks.compactMap { t in
        guard t.list != .done, t.list != .discarded, !t.lintSetup, let pr = t.pr, let prRepo = pullRequestRepo(pr),
              let number = pullRequestNumber(pr), let repo = t.cardRepo, repo.lowercased() == prRepo.lowercased(),
              let rule = rules[t.project], rule.lint, let created = t.created, ruleActive(since: rule.lintSince, at: created),
              let lint = book[repo: repo]?.lint, case .configured(_, let check?) = lint, !check.isEmpty,
              seen.insert(t.id).inserted else { return nil }
        return LintReadJob(card: t.id, repo: repo, pr: number, lint: lint)
    }
}

/// One job: reads the PR and returns the line to comment after `comments`, or nil.
public func lintReadLine(job: LintReadJob, comments: [TrelloComment], runner: any CommandRunner) -> String? {
    guard let read = readLintVerdict(repo: job.repo, pr: job.pr, lint: job.lint, runner: runner) else { return nil }
    return lintLineToWrite(comments: comments, repo: job.repo, head: read.head, verdict: read.verdict)
}
