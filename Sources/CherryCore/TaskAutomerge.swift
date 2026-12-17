import Foundation

// CF-391: in a single PR deliverable, a task PR whose target is not the repo's base (the configured base, or else the
// default branch) merges by itself once every check is green. The single PR into the base still waits for
// `approve <owner/repo>@<sha>` at the production rollout, so a PR into the base is never merged here.
// The card lines go to the card and are read by the dispatcher, so they stay English
// (Tests/CherryCoreTests/Fixtures/machine-read/TaskAutomerge.txt).

/// One entry of `statusCheckRollup`: a check run (`name`, `status`, `conclusion`) or a commit status (`context`, `state`).
public struct TaskPRCheck: Equatable, Sendable, Decodable {
    public var name: String
    public var status: String?
    public var conclusion: String?
    public var state: String?
    public init(name: String, status: String?, conclusion: String?, state: String?) {
        self.name = name; self.status = status; self.conclusion = conclusion; self.state = state
    }
    private enum Keys: String, CodingKey { case name, context, status, conclusion, state }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        let name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        self.name = name.isEmpty ? (try c.decodeIfPresent(String.self, forKey: .context) ?? "") : name
        status = try c.decodeIfPresent(String.self, forKey: .status)
        conclusion = try c.decodeIfPresent(String.self, forKey: .conclusion)
        state = try c.decodeIfPresent(String.self, forKey: .state)
    }
}

/// What `gh pr view --json headRefOid,reviewDecision,statusCheckRollup,state,baseRefName` says about a task PR.
public struct TaskPRView: Equatable, Sendable, Decodable {
    public var headRefOid: String
    public var reviewDecision: String
    public var checks: [TaskPRCheck]
    public var state: String
    public var baseRefName: String
    public init(headRefOid: String, reviewDecision: String, checks: [TaskPRCheck], state: String, baseRefName: String) {
        self.headRefOid = headRefOid; self.reviewDecision = reviewDecision; self.checks = checks; self.state = state; self.baseRefName = baseRefName
    }
    private enum Keys: String, CodingKey { case headRefOid, reviewDecision, statusCheckRollup, state, baseRefName }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        headRefOid = try c.decode(String.self, forKey: .headRefOid)
        reviewDecision = try c.decodeIfPresent(String.self, forKey: .reviewDecision) ?? ""
        checks = try c.decodeIfPresent([TaskPRCheck].self, forKey: .statusCheckRollup) ?? []
        state = try c.decode(String.self, forKey: .state)
        baseRefName = try c.decode(String.self, forKey: .baseRefName)
    }
}

/// What to do with one task PR.
public enum TaskAutomergeDecision: Equatable, Sendable {
    /// `Single PR: off`: nothing changes, nothing is read or written.
    case modeOff
    /// The PR targets the base: never merged here, whatever its checks say.
    case targetsBase(String)
    /// Not merged now, for this reason.
    case hold(String)
    case merge
}

/// A finished check that counts as green. A skipped check does not: it proves nothing.
private let passing: Set<String> = ["SUCCESS", "NEUTRAL"]

/// Why `check` is not green, or nil when it is.
private func notGreen(_ check: TaskPRCheck) -> String? {
    let label = check.name.isEmpty ? "without a name" : check.name
    if let state = check.state, !state.isEmpty, check.status == nil {
        if state == "SUCCESS" { return nil }
        return state == "PENDING" || state == "EXPECTED" ? "check \(label) is still pending" : "check \(label) is \(state)"
    }
    guard check.status == "COMPLETED" else { return "check \(label) is still pending" }
    let conclusion = check.conclusion ?? ""
    if passing.contains(conclusion) { return nil }
    return "check \(label) is \(conclusion.isEmpty ? "without a conclusion" : conclusion)"
}

/// The decision for one task PR, in this order: the mode, the base, then the PR's own state.
public func taskAutomergeDecision(singlePR: Bool, base: String, expectedHead: String, view: TaskPRView) -> TaskAutomergeDecision {
    guard singlePR else { return .modeOff }
    guard !base.isEmpty else { return .hold("the base branch is not known") }
    if view.baseRefName == base { return .targetsBase(base) }
    guard view.state == "OPEN" else { return .hold("the PR is \(view.state), not OPEN") }
    guard view.headRefOid == expectedHead else { return .hold("head is \(view.headRefOid), expected \(expectedHead)") }
    if view.reviewDecision == "CHANGES_REQUESTED" { return .hold("a review requested changes") }
    guard !view.checks.isEmpty else { return .hold("the repo has no checks on this PR, and an empty green does not count") }
    // Red before pending: a red check is the more useful reason.
    let reasons = view.checks.compactMap(notGreen)
    if let red = reasons.first(where: { !$0.hasSuffix("still pending") }) { return .hold(red) }
    if let pending = reasons.first { return .hold(pending) }
    return .merge
}

/// What happened to one task PR. `line` goes on the card; nil when the mode is off.
public struct TaskAutomergeOutcome: Equatable, Sendable {
    public var merged: Bool
    public var line: String?
    public init(merged: Bool, line: String?) { self.merged = merged; self.line = line }
}

private let here = FileManager.default.temporaryDirectory

/// Reads the task PR, decides, and merges it with a merge commit pinned to `expectedHead` when every rule allows it.
/// `base` is the base configured for the repo; nil reads the default branch with `gh repo view --json defaultBranchRef`.
/// Never `--admin`, `--squash`, `--rebase` or `--auto`; a failed merge is reported, not retried.
public func taskAutomerge(repo: String, number: Int, expectedHead: String, singlePR: Bool, base: String?, runner: any CommandRunner) -> TaskAutomergeOutcome {
    guard singlePR else { return TaskAutomergeOutcome(merged: false, line: nil) }
    let name = "\(repo)#\(number)"
    func held(_ why: String) -> TaskAutomergeOutcome { TaskAutomergeOutcome(merged: false, line: "Not automerged: \(name): \(why)") }
    func message(_ r: CommandResult) -> String {
        let text = r.err.trimmingCharacters(in: .whitespacesAndNewlines)
        return (text.isEmpty ? r.out.trimmingCharacters(in: .whitespacesAndNewlines) : text).split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
    }

    var target = base?.trimmingCharacters(in: .whitespaces) ?? ""
    if target.isEmpty {
        struct Repo: Decodable { struct Ref: Decodable { var name: String }; var defaultBranchRef: Ref }
        let r = runner.run(["gh", "repo", "view", repo, "--json", "defaultBranchRef"], in: here)
        guard r.status == 0, let read = try? JSONDecoder().decode(Repo.self, from: Data(r.out.utf8)), !read.defaultBranchRef.name.isEmpty else {
            return held("the base branch could not be read: \(r.status == 0 ? "unreadable answer" : message(r))")
        }
        target = read.defaultBranchRef.name
    }

    let r = runner.run(["gh", "pr", "view", String(number), "--repo", repo, "--json", "headRefOid,reviewDecision,statusCheckRollup,state,baseRefName"], in: here)
    guard r.status == 0 else { return held("the PR could not be read: \(message(r))") }
    guard let view = try? JSONDecoder().decode(TaskPRView.self, from: Data(r.out.utf8)) else { return held("the PR could not be read: unreadable answer") }

    switch taskAutomergeDecision(singlePR: singlePR, base: target, expectedHead: expectedHead, view: view) {
    case .modeOff: return TaskAutomergeOutcome(merged: false, line: nil)
    case .targetsBase(let b): return held("it targets the base branch \(b), so it waits for approve \(repo)@<sha>")
    case .hold(let why): return held(why)
    case .merge: break
    }

    let merge = runner.run(["gh", "pr", "merge", String(number), "--repo", repo, "--merge", "--match-head-commit", expectedHead], in: here)
    guard merge.status == 0 else { return held("gh pr merge failed: \(message(merge))") }
    struct After: Decodable { struct C: Decodable { var oid: String }; var state: String; var mergeCommit: C? }
    let after = runner.run(["gh", "pr", "view", String(number), "--repo", repo, "--json", "state,mergeCommit"], in: here)
    let sha = after.status == 0 ? (try? JSONDecoder().decode(After.self, from: Data(after.out.utf8)))?.mergeCommit?.oid : nil
    return TaskAutomergeOutcome(merged: true, line: "Automerged: \(name)@\(sha.flatMap { $0.isEmpty ? nil : $0 } ?? "unknown (merge commit not read)")")
}

/// `cherry-flow automerge <owner/repo>#<n> --head <sha> --single-pr on|off [--base <branch>]`: the dispatcher's way in.
/// Prints the card line. Exit 0 when merged, 1 when nothing merged, 2 on wrong use (nothing runs).
public func runAutomergeCommand(_ args: [String], runner: any CommandRunner) -> (code: Int32, output: String) {
    let usage = "usage: cherry-flow automerge <owner/repo>#<n> --head <sha> --single-pr on|off [--base <branch>]"
    guard args.first == "automerge", args.count >= 2 else { return (2, usage) }
    var options: [String: String] = [:]
    var i = 2
    while i < args.count {
        let key = args[i]
        guard ["--head", "--single-pr", "--base"].contains(key), options[key] == nil, i + 1 < args.count, !args[i + 1].hasPrefix("--") else { return (2, usage) }
        options[key] = args[i + 1]
        i += 2
    }
    guard let m = args[1].wholeMatch(of: /([A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+)#([0-9]+)/), let number = Int(m.2),
          let head = options["--head"], head.wholeMatch(of: /[0-9a-fA-F]{7,64}/) != nil,
          let mode = options["--single-pr"], mode == "on" || mode == "off" else { return (2, usage) }
    let out = taskAutomerge(repo: String(m.1), number: number, expectedHead: head, singlePR: mode == "on", base: options["--base"], runner: runner)
    return (out.merged ? 0 : 1, out.line ?? "Single PR: off, so task PRs are not automerged.")
}
