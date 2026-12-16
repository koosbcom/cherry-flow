import Foundation
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

// CF-326: one pass of the risk evaluation for one PR. Reads the PR, rates it, runs the judge, keeps the comment,
// decides auto-merge and writes the log. Two modes: `refresh` on every dispatcher tick and `gate` just before a merge.
// It never merges: an eligible PR comes back with `action = merge` and the caller merges at `head`.
// cardText, reasons and log lines are read by the dispatcher, so they stay English.

/// Evaluates one PR and returns what the dispatcher does next. Never calls `gh pr merge`.
/// `refresh` with no cached verdict posts the comment with the judge pending, then runs the judge once and saves it,
/// so the next call edits the comment with the verdict. `gate` with no cached verdict runs the judge before deciding;
/// when the judge cannot run it stays pending and the PR waits.
public func riskRefresh(_ req: RiskRequest, runner: any CommandRunner, clock: @Sendable () -> Date,
                        sleep: @Sendable (Double) async -> Void,
                        judgeRunner: any JudgeRunner = ProcessJudgeRunner(),
                        environment: [String: String] = ProcessInfo.processInfo.environment) async -> RiskOutput {
    // 1. The PR as it is now.
    let pr: PRSnapshot
    do { pr = try await readPRSnapshot(prURL: req.prURL, runner: runner, sleep: sleep) } catch {
        let why = "could not read the PR (\(snapshotErrorText(error)))"
        return RiskOutput(decision: .notEligible, eligible: false, action: .none, head: "", reasons: [why],
                          cardText: "Not eligible: \(why)", checks: 0, comment: .unchanged)
    }

    let dir = URL(fileURLWithPath: req.dir)
    let config = RefreshConfig(dir.appendingPathComponent("config.json"), repo: pr.repo)
    let repoOverride = readRepoOverride(URL(fileURLWithPath: req.overridesPath), repo: pr.repo)
    let stateURL = dir.appendingPathComponent("risk-state.json")
    var state = readRiskState(stateURL)

    // 2. Signals, radius and door. Importers count only in a worktree that sits on the PR's head.
    let reaches: MergeReach = pr.base.hasPrefix("feature/") ? .nothing : (repoOverride?.mergeReaches ?? .prod)
    let signals = riskSignals(files: pr.files, diff: pr.diff, testPaths: config.testPaths)
    let runtime = signals.kinds.filter { $0.value == .runtime }.map(\.key).sorted()
    let (repoDir, worktreeWhy) = worktreeOnHead(req.worktree, head: pr.head, runner: runner)
    let importers = riskImporters(changedRuntime: runtime, repoDir: repoDir, runner: runner)
    var radius = blastRadius(signals: signals, importers: importers)
    if let worktreeWhy, !runtime.isEmpty { radius.why.append(worktreeWhy) }
    let rule = RiskRating(radius: radius, door: door(signals: signals, mergeReaches: reaches))

    // 3. The judge.
    let pick = req.judge ?? riskJudgeDefaultFallback
    let input = riskJudgeInput(diff: pr.diff, signals: signals, provider: pick.provider, model: pick.model)
    let cached = state.judgeCache[input.key]
    let cacheHit: Bool
    if case .ok = cached { cacheHit = true } else if case .failed = cached { cacheHit = true } else { cacheHit = false }
    func runJudge() async -> JudgeStatus {
        await runRiskJudge(input: input, changedFiles: pr.files, pick: pick, fallback: req.fallback ?? riskJudgeDefaultFallback,
                           runner: judgeRunner, environment: environment, state: &state)
    }
    var judge: JudgeStatus
    var judgeAfterComment = false
    if cacheHit, let cached { judge = cached }
    else if input.partial { judge = .partial }
    else if req.mode == .gate {
        judge = await runJudge()
        // A judge that never got to answer is not a verdict: stay pending, so the gate waits rather than refuses.
        if case .failed(let why) = judge, judgeCouldNotRun(why) {
            state.judgeCache[input.key] = nil
            judge = .pending
        }
    } else {
        judge = .pending
        judgeAfterComment = true
    }

    // 4. The gate.
    let gateCtx = RiskGateContext(
        autoMerge: repoOverride?.autoMerge ?? config.autoMerge,
        allowed: req.allowed ?? true,
        lockReason: readAutoMergeLocks(dir: dir).flatMap { autoMergeLock(repo: pr.repo, locks: $0) },
        pause: state.pauses.first { $0.key.lowercased() == pr.repo.lowercased() }?.value,
        resumedAt: repoOverride?.autoMergeResumedAt,
        kind: req.kind, isDraft: pr.isDraft, prHead: pr.head,
        verifiedHead: req.verifiedHead ?? (req.mode == .refresh ? pr.head : ""),
        checks: pr.checks, required: pr.required, behindBy: pr.behindBy, mergeable: pr.mergeable,
        branchUpdatedFor: state.branchUpdated[req.prURL], maxDiffLines: config.maxDiffLines)
    var ev = RiskEvaluation(repo: pr.repo, pr: pr.number, head: pr.head, base: pr.base, signals: signals,
                            importers: totalImporters(importers), rule: rule, judge: judge,
                            final: combineRisk(rule: rule, judge: judge), mergeReaches: reaches, autoMerge: .off)
    let gate = riskEligibility(ev, gateCtx)
    ev.autoMerge = gate.row

    let decision = gate.decision
    var reasons = gate.reasons
    var action = RiskOutput.Action.none
    if req.mode == .gate {
        switch gate.action {
        case .merge: action = .merge
        case .updateBranch:
            let r = runner.run(["gh", "pr", "update-branch", req.prURL], in: FileManager.default.temporaryDirectory)
            if r.status == 0 {
                state.branchUpdated[req.prURL] = pr.head
                action = .updatedBranch
            } else {
                let err = r.err.trimmingCharacters(in: .whitespacesAndNewlines)
                reasons.append("could not update the branch: \(err.isEmpty ? "gh exited \(r.status)" : err)")
            }
        case .none: break
        }
    }

    // 5. The comment: at most one write. The judge runs after it in refresh, so the pending comment goes out first.
    var comment = RiskOutput.Comment.off
    if riskCommentOn(nil, override: repoOverride) {
        let body = renderRiskComment(ev, lang: repoOverride?.riskLanguage ?? .en, ratedAt: clock())
        switch upsertRiskComment(repo: pr.repo, number: pr.number, prURL: req.prURL, body: body, bodyHash: riskBodyHash(body),
                                 head: pr.head, state: &state, runner: runner) {
        case .unchanged: comment = .unchanged
        case .edited: comment = .edited
        case .posted: comment = .posted
        case .retryLater: comment = .retryLater
        case .failed: comment = .failed
        }
    }
    if judgeAfterComment { _ = await runJudge() }

    // 6. The log and the state.
    // Refresh reports eligibility too, but only gate hands back the merge.
    let eligible = gate.action == .merge(pr.head)
    let line = RiskLogLine(
        at: clock(), card: req.card, repo: pr.repo, pr: pr.number, title: pr.title, head: pr.head, base: pr.base,
        kinds: FileKind.allCases.filter(Set(signals.kinds.values).contains), hardBlocks: signals.hardBlocks,
        rule: RiskLogRating(radius: rule.radius.value, door: rule.door.value),
        judge: logJudge(judge, pick: pick, cacheHit: cacheHit),
        final: RiskLogRating(radius: ev.final.radius.value, door: ev.final.door.value),
        reviewEffort: signals.effort, mergeReaches: reaches,
        checks: RiskLogChecks(count: pr.checks.count, state: checksState(pr.checks, required: pr.required)),
        decision: decision, reasons: reasons)
    _ = try? appendRiskLog(line, to: dir.appendingPathComponent("risk-log.jsonl"))
    try? writeRiskStateAtomically(state, to: stateURL)

    return RiskOutput(decision: decision, eligible: eligible, action: action, head: pr.head, reasons: reasons,
                      cardText: cardText(decision: decision, eligible: eligible, pr: pr, reasons: reasons),
                      checks: pr.checks.count, comment: comment)
}

// MARK: - Inputs

/// The parts of config.json the refresh reads. A repo's own `testPaths` and `maxDiffLines` win over the top-level ones.
struct RefreshConfig {
    var testPaths = defaultRiskTestPaths
    var maxDiffLines = 400
    var autoMerge = false

    init(_ url: URL, repo: String) {
        guard let data = try? Data(contentsOf: url) else { return }
        struct R: Decodable { var testPaths: [String]?; var maxDiffLines: Int? }
        struct C: Decodable { var testPaths: [String]?; var maxDiffLines: Int?; var repos: [String: R]? }
        autoMerge = configAutoMerge(configJSON: data, repo: repo)
        guard let c = try? JSONDecoder().decode(C.self, from: data) else { return }
        let r = (c.repos ?? [:]).first { $0.key.lowercased() == repo.lowercased() }?.value
        if let paths = r?.testPaths ?? c.testPaths, !paths.isEmpty { testPaths = paths }
        if let max = r?.maxDiffLines ?? c.maxDiffLines { maxDiffLines = max }
    }
}

/// The repo's entry in dispatcher-overrides.json, matched without case. Missing or unreadable: nil.
func readRepoOverride(_ url: URL, repo: String) -> RepoOverride? {
    struct O: Decodable { var repos: [String: RepoOverride]? }
    guard let data = try? Data(contentsOf: url), let o = try? riskJSONDecoder().decode(O.self, from: data) else { return nil }
    return (o.repos ?? [:]).first { $0.key.lowercased() == repo.lowercased() }?.value
}

/// risk-state.json; missing or unreadable reads as an empty state.
func readRiskState(_ url: URL) -> RiskState {
    guard let data = try? Data(contentsOf: url) else { return RiskState() }
    return (try? riskJSONDecoder().decode(RiskState.self, from: data)) ?? RiskState()
}

/// Writes the state to a temporary file beside it, then renames it over the old one, so a reader never sees half a file.
func writeRiskStateAtomically(_ state: RiskState, to url: URL) throws {
    let data = try riskJSONEncoder().encode(state)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    let tmp = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
    try data.write(to: tmp)
    guard rename(tmp.path, url.path) == 0 else {
        let code = POSIXErrorCode(rawValue: errno) ?? .EIO
        try? FileManager.default.removeItem(at: tmp)
        throw POSIXError(code)
    }
}

/// The worktree folder when its HEAD is the PR's head; otherwise nil and the reason importers stay unknown.
private func worktreeOnHead(_ worktree: String?, head: String, runner: any CommandRunner) -> (URL?, String?) {
    guard let worktree, !worktree.isEmpty else { return (nil, "importers unknown: no worktree on the PR head") }
    let r = runner.run(["git", "-C", worktree, "rev-parse", "HEAD"], in: URL(fileURLWithPath: worktree))
    let found = r.out.trimmingCharacters(in: .whitespacesAndNewlines)
    guard r.status == 0, !found.isEmpty else { return (nil, "importers unknown: could not read the worktree HEAD") }
    guard found.lowercased() == head.lowercased() else {
        return (nil, "importers unknown: worktree is at \(found.prefix(7)), not the PR head \(head.prefix(7))")
    }
    return (URL(fileURLWithPath: worktree), nil)
}

/// All changed files' importers as one count; the weakest method wins.
private func totalImporters(_ counts: [String: ImporterCount]) -> ImporterCount {
    let methods = Set(counts.values.map(\.method))
    let method: ImporterCount.Method = methods.contains(.unknown) ? .unknown : methods.contains(.approx) ? .approx : .graph
    return ImporterCount(direct: counts.values.reduce(0) { $0 + $1.direct }, total: counts.values.reduce(0) { $0 + $1.total }, method: method)
}

/// A judge failure that means it never gave an answer: timed out, not found, or could not start.
/// An answer that was wrong or malformed is a real failure and still blocks.
func judgeCouldNotRun(_ why: String) -> Bool {
    ["timed out after", "claude not found", "could not make the judge's folder", "the judge's folder was not empty",
     "provider cannot run without tools", "judge exited with status"].contains { why.contains($0) }
}

// MARK: - Outputs

private func snapshotErrorText(_ error: Error) -> String {
    switch error as? RiskPRSnapshotError {
    case .badURL(let url): return "not a GitHub PR URL: \(url)"
    case .gh(let command, let status, let message):
        return "\(command.joined(separator: " ")) exited \(status)" + (message.isEmpty ? "" : ": \(message)")
    case .unreadable(let command, _): return "could not parse the output of \(command.joined(separator: " "))"
    case nil: return "\(error)"
    }
}

private func checksState(_ checks: [PRCheck], required: [String]) -> String {
    if strictGreen(checks: checks, required: required).green { return "green" }
    if checks.contains(where: { $0.bucket == .fail || $0.bucket == .cancel }) { return "failing" }
    if checks.contains(where: { $0.bucket == .pending }) { return "pending" }
    return "not green"
}

private func logJudge(_ judge: JudgeStatus, pick: ResolvedPick, cacheHit: Bool) -> RiskLogJudge {
    var out = RiskLogJudge(status: judge.status, provider: pick.provider, model: pick.model, cacheHit: cacheHit)
    if case .ok(let v) = judge { out.radius = v.blastRadius; out.door = v.door }
    return out
}

/// The line the dispatcher puts on the card: the merge it may make, what it waits for, or why the PR is not eligible.
func cardText(decision: RiskDecision, eligible: Bool, pr: PRSnapshot, reasons: [String]) -> String {
    let joined = reasons.joined(separator: "; ")
    if eligible {
        return "Auto-merged \(pr.repo)#\(pr.number) at \(pr.head.prefix(7)): two-way, small, all \(pr.checks.count) checks green."
    }
    if decision == .eligibleWaiting { return "Waiting: \(joined)" }
    return "Not eligible: \(joined)"
}
