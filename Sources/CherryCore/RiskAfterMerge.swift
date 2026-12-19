import Foundation

// CF-327: what happens after the dispatcher auto-merged a PR. The dispatcher merges with `--match-head-commit`;
// these functions only record what it did. `riskMerged` turns the comment's Auto-merge row into "Merged at <sha7>"
// and logs a `merged` line. `riskScanReverts`, run every 30 minutes, pauses a repo when a merged PR reverts one of
// its auto-merges. Notices, card text and log reasons are read by the dispatcher, so they stay English.

/// Where Cherry Flow writes dispatcher-overrides.json.
public let riskDefaultOverridesPath = FileManager.default.homeDirectoryForCurrentUser.path
    + "/Library/Application Support/Cherry Flow/dispatcher-overrides.json"

/// How far back the revert scan looks for auto-merges, in seconds.
let riskRevertScanWindow: TimeInterval = 30 * 24 * 3600

/// Records an auto-merge of `prURL` at `head` that landed as `mergeSha`. Edits the risk comment so its Auto-merge row
/// says "Merged at <sha7>" (unless the repo turned the comment off) and appends a `merged` line to risk-log.jsonl.
public func riskMerged(dir: String, card: String, prURL: String, head: String, mergeSha: String,
                       runner: any CommandRunner, clock: @Sendable () -> Date,
                       overridesPath: String = riskDefaultOverridesPath) async -> RiskOutput {
    let sha7 = String(mergeSha.prefix(7))
    guard let (repo, number) = try? prRepoAndNumber(prURL) else {
        let why = "not a GitHub PR URL: \(prURL)"
        return RiskOutput(decision: .merged, eligible: false, action: .none, head: head, reasons: [why],
                          cardText: "Merged at \(sha7), but \(why)", checks: 0, comment: .unchanged)
    }
    let folder = URL(fileURLWithPath: dir)
    let logURL = folder.appendingPathComponent("risk-log.jsonl")
    let stateURL = folder.appendingPathComponent("risk-state.json")
    let lastLine = readRiskLog(logURL).last { $0.pr == number && $0.repo.lowercased() == repo.lowercased() }
    let repoOverride = readRepoOverride(URL(fileURLWithPath: overridesPath), repo: repo)

    var comment = RiskOutput.Comment.off
    if riskCommentOn(nil, override: repoOverride) {
        var state = readRiskState(stateURL)
        let lang = repoOverride?.riskLanguage ?? .en
        let body = mergedCommentBody(repo: repo, prURL: prURL, sha: mergeSha, lang: lang, state: state, runner: runner)
            ?? renderRiskComment(evaluation(from: lastLine, repo: repo, pr: number, head: head, sha: mergeSha),
                                 lang: lang, ratedAt: lastLine?.at ?? clock())
        switch upsertRiskComment(repo: repo, number: number, prURL: prURL, body: body, bodyHash: riskBodyHash(body),
                                 head: head, state: &state, runner: runner) {
        case .unchanged: comment = .unchanged
        case .edited: comment = .edited
        case .posted: comment = .posted
        case .retryLater: comment = .retryLater
        case .failed: comment = .failed
        }
        try? writeRiskStateAtomically(state, to: stateURL)
    }

    // A merge always gets its own line; the last evaluation fills in what this call does not know.
    var line = lastLine ?? RiskLogLine(
        at: clock(), card: card, repo: repo, pr: number, title: "", head: head, base: "", kinds: [], hardBlocks: [],
        rule: RiskLogRating(radius: .small, door: .twoWay), judge: RiskLogJudge(status: "pending"),
        final: RiskLogRating(radius: .small, door: .twoWay), reviewEffort: DiffEffort(), mergeReaches: .prod,
        checks: RiskLogChecks(count: 0, state: "green"), decision: .merged, reasons: [])
    line.at = clock()
    line.card = card
    line.head = head
    line.decision = .merged
    line.reasons = []
    line.mergeSha = mergeSha
    _ = try? appendRiskLog(line, to: logURL)

    return RiskOutput(decision: .merged, eligible: false, action: .none, head: head, reasons: [],
                      cardText: "Merged \(repo)#\(number) at \(sha7).", checks: line.checks.count, comment: comment)
}

/// The saved comment with its Auto-merge row swapped for the merged one, so every other row keeps its reasons.
/// Nil when no comment is saved, it cannot be read, or it has no Auto-merge row: the caller renders one from the log.
private func mergedCommentBody(repo: String, prURL: String, sha: String, lang: RiskLanguage, state: RiskState,
                               runner: any CommandRunner) -> String? {
    guard let saved = state.comments[prURL] else { return nil }
    let r = runner.run(["gh", "api", "repos/\(repo)/issues/comments/\(saved.id)"], in: FileManager.default.temporaryDirectory)
    struct Comment: Decodable { var body: String? }
    guard r.status == 0, let body = (try? JSONDecoder().decode(Comment.self, from: Data(r.out.utf8)))?.body,
          body.drop(while: \.isWhitespace).hasPrefix(RISK_COMMENT_MARKER) else { return nil }

    let t = RiskText.of(lang)
    let labels = Set(RiskLanguage.allCases.map { RiskText.of($0).autoMergeLabel })
    let row = AutoMergeRow.merged(sha: sha)
    var replaced = false
    let lines = body.components(separatedBy: "\n").map { line -> String in
        guard !replaced, labels.contains(where: { line.hasPrefix("| \($0) |") }) else { return line }
        replaced = true
        return "| \(t.autoMergeLabel) | \(t.autoMergeRating(row)) | \(t.autoMergeMerged(String(sha.prefix(7)))) |"
    }
    return replaced ? lines.joined(separator: "\n") : nil
}

/// The last evaluation as the log kept it, with auto-merge set to merged. The log keeps ratings, not their reasons.
private func evaluation(from line: RiskLogLine?, repo: String, pr: Int, head: String, sha: String) -> RiskEvaluation {
    let rule = line?.rule ?? RiskLogRating(radius: .small, door: .twoWay)
    let final = line?.final ?? rule
    var judge = JudgeStatus.pending
    switch line?.judge.status {
    case "ok":
        if let radius = line?.judge.radius, let door = line?.judge.door {
            judge = .ok(JudgeVerdict(blastRadius: radius, door: door, why: ""))
        }
    case "partial": judge = .partial
    case "failed": judge = .failed("")
    default: break
    }
    func rating(_ r: RiskLogRating) -> RiskRating { RiskRating(radius: Rated(r.radius), door: Rated(r.door)) }
    let signals = RiskSignals(hardBlocks: line?.hardBlocks ?? [], effort: line?.reviewEffort ?? DiffEffort())
    return RiskEvaluation(repo: repo, pr: pr, head: head, base: line?.base ?? "", signals: signals,
                          importers: ImporterCount(direct: 0, total: 0, method: .unknown), rule: rating(rule), judge: judge,
                          final: rating(final), mergeReaches: line?.mergeReaches ?? .prod, autoMerge: .merged(sha: sha))
}

// MARK: - Revert scan

/// A repo paused by a revert, and the text the dispatcher posts on the reverted PR's card.
public struct RevertNotice: Codable, Equatable, Sendable {
    public var repo: String
    public var card: String
    public var pr: Int
    public var revertPr: Int
    public var text: String
    public init(repo: String, card: String, pr: Int, revertPr: Int, text: String) {
        self.repo = repo; self.card = card; self.pr = pr; self.revertPr = revertPr; self.text = text
    }
}

/// Looks for merged PRs that revert an auto-merge, in each repo with a `merged` log line in the last 30 days.
/// Each new revert pauses its repo in risk-state.json, logs a `paused` line and comes back as a notice.
/// A revert already recorded is skipped, so a second scan with nothing new returns nothing and writes nothing.
public func riskScanReverts(dir: String, runner: any CommandRunner, clock: @Sendable () -> Date) async -> [RevertNotice] {
    let folder = URL(fileURLWithPath: dir)
    let logURL = folder.appendingPathComponent("risk-log.jsonl")
    let stateURL = folder.appendingPathComponent("risk-state.json")
    let log = readRiskLog(logURL)
    let now = clock()
    let since = now.addingTimeInterval(-riskRevertScanWindow)

    var repos: [String] = []
    for line in log where line.decision == .merged && line.at >= since {
        if !repos.contains(where: { $0.lowercased() == line.repo.lowercased() }) { repos.append(line.repo) }
    }
    guard !repos.isEmpty else { return [] }

    var state = readRiskState(stateURL)
    var notices: [RevertNotice] = []
    for repo in repos {
        let r = runner.run(["gh", "pr", "list", "--repo", repo, "--state", "merged", "--limit", "30",
                            "--json", "number,title,body,mergedAt"], in: FileManager.default.temporaryDirectory)
        guard r.status == 0, let prs = try? riskJSONDecoder().decode([MergedPR].self, from: Data(r.out.utf8)) else { continue }
        let mine = log.filter { $0.repo.lowercased() == repo.lowercased() }
        let merges = mine.filter { $0.decision == .merged }

        // Oldest first, so the newest revert is the one the pause keeps.
        for pr in prs.sorted(by: { $0.mergedAt < $1.mergedAt }) {
            guard let hit = isRevertOf(pr, autoMerges: merges) else { continue }
            let text = "Auto-merge for \(repo) is paused: #\(pr.number) reverted #\(hit.pr). Resume it in Cherry Flow ▸ Settings."
            let key = state.pauses.keys.first { $0.lowercased() == repo.lowercased() } ?? repo
            let seen = state.pauses[key]?.revertPr == pr.number
                || mine.contains { $0.decision == .paused && $0.pr == hit.pr && $0.reasons.contains(text) }
            if seen { continue }

            state.pauses[key] = RiskPause(at: now, pr: hit.pr, revertPr: pr.number)
            let merged = merges.last { $0.pr == hit.pr }
            let card = merged?.card ?? ""
            if var line = merged {
                line.at = now
                line.decision = .paused
                line.reasons = [text]
                _ = try? appendRiskLog(line, to: logURL)
            }
            notices.append(RevertNotice(repo: repo, card: card, pr: hit.pr, revertPr: pr.number, text: text))
        }
    }
    if !notices.isEmpty { try? writeRiskStateAtomically(state, to: stateURL) }
    return notices
}
