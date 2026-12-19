import Foundation

// CF-320: the auto-merge gate. A pure decision: merge now, wait and decide again, or leave the PR to the owner,
// with every reason at once. Reasons go to risk-log.jsonl and the approval request, so they stay English.

/// Strictly green: at least one check, every check `pass`, and each required check present and `pass`.
/// GitHub counts `skipped` and `neutral` as success; here only `pass` does.
public func strictGreen(checks: [PRCheck], required: [String]) -> (green: Bool, why: [String]) {
    var why: [String] = []
    if checks.isEmpty { why.append("no CI checks") }
    for c in checks where c.bucket != .pass { why.append("check \(c.name) \(c.bucket.rawValue)") }
    let names = Set(checks.map(\.name))
    for name in required where !names.contains(name) { why.append("required check \(name) missing") }
    return (why.isEmpty, why)
}

/// Everything about the PR and the repo that the gate needs besides the evaluation itself.
public struct RiskGateContext: Equatable, Sendable {
    public var autoMerge: Bool
    /// Whether the dispatcher allows auto-merge in this repo.
    public var allowed: Bool
    /// From auto-merge-locks.json; owner names stay out of the code.
    public var lockReason: String?
    public var pause: RiskPause?
    public var resumedAt: Date?
    public var kind: RiskPRKind
    public var isDraft: Bool
    /// The PR's head on GitHub right now.
    public var prHead: String
    /// The head whose checks were read.
    public var verifiedHead: String
    public var checks: [PRCheck]
    public var required: [String]
    public var behindBy: Int
    /// `nil` while GitHub is still computing it; never mergeable.
    public var mergeable: Bool?
    /// The PR head after the branch was last updated from its base, if it was.
    public var branchUpdatedFor: String?
    public var maxDiffLines: Int

    public init(autoMerge: Bool, allowed: Bool, lockReason: String?, pause: RiskPause?, resumedAt: Date?, kind: RiskPRKind,
                isDraft: Bool, prHead: String, verifiedHead: String, checks: [PRCheck], required: [String], behindBy: Int,
                mergeable: Bool?, branchUpdatedFor: String?, maxDiffLines: Int = 400) {
        self.autoMerge = autoMerge; self.allowed = allowed; self.lockReason = lockReason; self.pause = pause; self.resumedAt = resumedAt
        self.kind = kind; self.isDraft = isDraft; self.prHead = prHead; self.verifiedHead = verifiedHead; self.checks = checks
        self.required = required; self.behindBy = behindBy; self.mergeable = mergeable; self.branchUpdatedFor = branchUpdatedFor
        self.maxDiffLines = maxDiffLines
    }
}

/// What the caller does next. A conflict with the base is not an action: it is a refusal reason, and the normal
/// approval request's send-back flow handles it.
public enum RiskGateAction: Equatable, Sendable {
    case none
    case updateBranch
    /// Merge with the head pinned to the rated commit.
    case merge(String)
}

/// The gate's answer. An eligible PR comes back as `eligible-waiting` with `action == .merge(head)`: it is not
/// merged until the caller merges it, and then logs `merged`.
public struct RiskGateResult: Equatable, Sendable {
    public var decision: RiskDecision
    public var row: AutoMergeRow
    public var reasons: [String]
    public var action: RiskGateAction
    public init(decision: RiskDecision, row: AutoMergeRow, reasons: [String], action: RiskGateAction = .none) {
        self.decision = decision; self.row = row; self.reasons = reasons; self.action = action
    }
}

func prKindLabel(_ kind: RiskPRKind) -> String {
    switch kind {
    case .task: return "task PR"
    case .featureBranch: return "feature branch PR"
    case .stage: return "stage PR"
    case .promote: return "promote PR"
    case .single: return "single PR"
    }
}

/// Decides whether a PR may auto-merge now. Transient states (judge pending, mergeability unknown, behind the base
/// with nothing else wrong) never become a request to the owner: they wait or update the branch, and the caller
/// decides again later.
public func riskEligibility(_ ev: RiskEvaluation, _ ctx: RiskGateContext) -> RiskGateResult {
    if ctx.kind != .task {
        return RiskGateResult(decision: .notApplicable, row: .notForThisPR(ctx.kind), reasons: ["Not for this PR (\(prKindLabel(ctx.kind)))"])
    }
    // The owner's lock comes before Off: a locked repo never gets `autoMerge` in the overrides, so it would
    // otherwise always read Off and hide why.
    if let lock = ctx.lockReason {
        return RiskGateResult(decision: .notEligible, row: .notEligible([lock]), reasons: [lock])
    }
    if !ctx.autoMerge { return RiskGateResult(decision: .off, row: .off, reasons: ["Off for this repo"]) }
    if !ctx.allowed {
        let why = "Auto-merge is not allowed for this repo"
        return RiskGateResult(decision: .notEligible, row: .notEligible([why]), reasons: [why])
    }
    if let pause = ctx.pause, pauseActive(pause, resumedAt: ctx.resumedAt) {
        return RiskGateResult(decision: .paused, row: .paused(revertPr: pause.revertPr), reasons: ["Paused after revert PR #\(pause.revertPr)"])
    }

    var refusals: [String] = []
    if ctx.isDraft { refusals.append("PR is a draft") }
    if ev.head != ctx.prHead || ev.head != ctx.verifiedHead { refusals.append("head moved after rating") }
    if ev.final.door.value != .twoWay { refusals.append("door \(ev.final.door.value.rawValue), needs two-way") }
    if ev.final.radius.value != .small { refusals.append("blast radius \(ev.final.radius.value.rawValue), needs small") }
    switch ev.judge {
    case .failed(let error): refusals.append("AI judge failed: \(error)")
    case .partial: refusals.append("AI judge saw a partial diff")
    case .ok, .pending: break
    }
    refusals += ev.signals.hardBlocks
    let lines = ev.signals.effort.nonTestLines
    if lines > ctx.maxDiffLines { refusals.append("non-test diff \(lines) lines > \(ctx.maxDiffLines)") }
    refusals += strictGreen(checks: ctx.checks, required: ctx.required).why
    if ctx.mergeable == false { refusals.append("conflicts with base") }
    if !refusals.isEmpty { return RiskGateResult(decision: .notEligible, row: .notEligible(refusals), reasons: refusals) }

    var waiting: [String] = []
    if case .pending = ev.judge { waiting.append("waiting for the AI judge") }
    if ctx.mergeable == nil { waiting.append("GitHub is still computing mergeability") }
    if !waiting.isEmpty { return RiskGateResult(decision: .eligibleWaiting, row: .eligible(missing: waiting), reasons: waiting) }

    if ctx.behindBy > 0 {
        if ctx.branchUpdatedFor != ctx.prHead {
            let why = ["behind base by \(ctx.behindBy) commits, updating the branch"]
            return RiskGateResult(decision: .eligibleWaiting, row: .eligible(missing: why), reasons: why, action: .updateBranch)
        }
        let why = ["behind base after one update"]
        return RiskGateResult(decision: .notEligible, row: .notEligible(why), reasons: why)
    }
    return RiskGateResult(decision: .eligibleWaiting, row: .eligible(missing: []), reasons: [], action: .merge(ev.head))
}
