import Foundation

// CF-328: the single PR of a deliverable gets the same risk comment as a task PR, edited in place on every sync.
// It goes through riskRefresh in refresh mode with kind single, so the auto-merge row reads "Not for this PR" and
// nothing here merges: the production rollout does that, with approval.

/// The request for one single PR. Refresh mode, kind single, no worktree and no `allowed`: the gate always answers
/// not-applicable for a single PR. The judge is the repo's effective verifier, else `claude`.
public func singlePRRiskRequest(repo: String, url: URL, dispatcherDir: String, overridesPath: String,
                                verifier: ResolvedPick?) -> RiskRequest {
    // `card` is only written to the risk log; the single PR has no card of its own, so the log names the repo.
    RiskRequest(mode: .refresh, dir: dispatcherDir, overridesPath: overridesPath, card: "single PR \(repo)",
                prURL: url.absoluteString, kind: .single,
                judge: verifier ?? riskJudgeDefaultFallback, fallback: riskJudgeDefaultFallback)
}

/// Seconds to wait before trying the comment again, or nil when it needs no retry. riskRefresh does not hand back
/// GitHub's Retry-After, so a rate-limited write waits the default the comment step uses when none is named.
public func singlePRRiskRetryWait(_ out: RiskOutput) -> Double? {
    out.comment == .retryLater ? Double(RISK_COMMENT_DEFAULT_WAIT) : nil
}

/// The reason for `jobProblems` when the risk comment could not be written, or nil when it was written or left alone.
/// A single PR that was read always comes back not-applicable, so any other decision means the PR could not be read.
/// The reasons come from gh and riskRefresh in English, like the single PR's own errors.
/// No output at all means the queue gave up before riskRefresh answered.
public func singlePRRiskProblem(_ out: RiskOutput?) -> String? {
    guard let out else { return "the risk check did not run" }
    if out.decision != .notApplicable { return out.reasons.joined(separator: "; ") }
    switch out.comment {
    case .posted, .edited, .unchanged, .off: return nil
    case .retryLater: return "GitHub limited the rate"
    case .failed: return "GitHub refused the comment"
    }
}

/// The repo's effective verifier for the judge, picked as the overrides are: repo, else project, else global. Nil when
/// none is set; the request then falls back to `claude`.
public func singlePRRiskVerifier(settings: AppSettings, project: ProjectStep9?, repo: String) -> ResolvedPick? {
    modelPick(.verifier, settings: settings, project: project, repo: repo).map(resolved)
}
