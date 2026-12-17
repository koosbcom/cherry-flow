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

/// A finished check that counts as green. A skipped or neutral check does not: it proves nothing (`gh pr checks` calls both
/// "skipping").
private let passing: Set<String> = ["SUCCESS"]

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
public func taskAutomerge(repo: String, number: Int, expectedHead: String, singlePR: Bool, base: String?, runner: any CommandRunner,
                          ledger: AutomergeLedger) -> TaskAutomergeOutcome {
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

    // A run after a merge this command sent but could not confirm: the ledger holds that attempt for this PR and head.
    // Any other merged PR (merged by hand, or never past the gate) is not recorded as Automerged.
    if view.state == "MERGED", view.headRefOid == expectedHead, view.baseRefName != target, !view.baseRefName.isEmpty,
       ledger.has(repo: repo, number: number, head: expectedHead),
       let recovered = confirmMerge(repo: repo, number: number, runner: runner, afterMerge: false) {
        ledger.clear(repo: repo, number: number, head: expectedHead)
        return recovered
    }

    switch taskAutomergeDecision(singlePR: singlePR, base: target, expectedHead: expectedHead, view: view) {
    case .modeOff: return TaskAutomergeOutcome(merged: false, line: nil)
    case .targetsBase(let b): return held("it targets the base branch \(b), so it waits for approve \(repo)@<sha>")
    case .hold(let why): return held(why)
    case .merge: break
    }

    // A merge queue on the target decides how and when it merges, whatever `--merge` says, so any queue holds the merge.
    switch mergeQueueMethod(repo: repo, branch: view.baseRefName, runner: runner) {
    case .unreadable(let why): return held("the merge queue could not be read: \(why)")
    case .method: return held("\(view.baseRefName) uses a merge queue")
    case .none: break
    }

    // Written before the merge, so a run after an unconfirmed merge can tell this attempt from a merge done elsewhere.
    guard ledger.mark(repo: repo, number: number, head: expectedHead) else { return held("the attempt could not be recorded") }
    let merge = runner.run(["gh", "pr", "merge", String(number), "--repo", repo, "--merge", "--match-head-commit", expectedHead], in: here)
    guard merge.status == 0 else {
        ledger.clear(repo: repo, number: number, head: expectedHead)
        return held("gh pr merge failed: \(message(merge))")
    }
    let out = confirmMerge(repo: repo, number: number, runner: runner, afterMerge: true) ?? held("the merge could not be confirmed")
    // Only an unconfirmed merge keeps its attempt for the next run.
    if !(out.line ?? "").hasPrefix("Merge not confirmed:") { ledger.clear(repo: repo, number: number, head: expectedHead) }
    return out
}

/// How many times the PR is read after `gh pr merge` before the merge counts as not confirmed.
private let confirmReads = 3

/// `Automerged:` only once the PR reads MERGED with its merge commit. After a merge that cannot be confirmed: a
/// `Merge not confirmed:` or `Not automerged:` line. Before a merge (`afterMerge` false), nil when it is not confirmed.
private func confirmMerge(repo: String, number: Int, runner: any CommandRunner, afterMerge: Bool) -> TaskAutomergeOutcome? {
    struct After: Decodable { struct C: Decodable { var oid: String }; var state: String; var mergeCommit: C? }
    let name = "\(repo)#\(number)"
    var problem = "unreadable answer"
    for _ in 0..<confirmReads {
        let r = runner.run(["gh", "pr", "view", String(number), "--repo", repo, "--json", "state,mergeCommit"], in: here)
        guard r.status == 0 else {
            problem = r.err.trimmingCharacters(in: .whitespacesAndNewlines).split(whereSeparator: \.isNewline).first.map(String.init) ?? "gh exited \(r.status)"
            continue
        }
        guard let after = try? JSONDecoder().decode(After.self, from: Data(r.out.utf8)) else { problem = "unreadable answer"; continue }
        if after.state == "MERGED", let sha = after.mergeCommit?.oid, sha.wholeMatch(of: /[0-9a-f]{40}|[0-9a-f]{64}/) != nil {
            return TaskAutomergeOutcome(merged: true, line: "Automerged: \(name)@\(sha)")
        }
        guard afterMerge else { return nil }
        if after.state != "MERGED" { return TaskAutomergeOutcome(merged: false, line: "Not automerged: \(name): gh pr merge returned, but the PR is \(after.state)") }
        problem = "no merge commit yet"
    }
    guard afterMerge else { return nil }
    return TaskAutomergeOutcome(merged: false, line: "Merge not confirmed: \(name): the merge commit could not be read (\(problem)); run cherry-flow automerge again to record it")
}

private enum QueueMethod { case none, method(String), unreadable(String) }

/// The merge method of the merge queue on `branch`.
private func mergeQueueMethod(repo: String, branch: String, runner: any CommandRunner) -> QueueMethod {
    let parts = repo.split(separator: "/", maxSplits: 1).map(String.init)
    guard parts.count == 2 else { return .unreadable("bad repo name") }
    let query = "query($owner:String!,$name:String!,$branch:String!){repository(owner:$owner,name:$name){mergeQueue(branch:$branch){configuration{mergeMethod}}}}"
    let r = runner.run(["gh", "api", "graphql", "-f", "query=\(query)", "-f", "owner=\(parts[0])", "-f", "name=\(parts[1])", "-f", "branch=\(branch)"], in: here)
    guard r.status == 0 else {
        return .unreadable(r.err.trimmingCharacters(in: .whitespacesAndNewlines).split(whereSeparator: \.isNewline).first.map(String.init) ?? "gh exited \(r.status)")
    }
    struct Page: Decodable {
        struct D: Decodable { var repository: R }
        struct R: Decodable { var mergeQueue: Q? }
        struct Q: Decodable { struct C: Decodable { var mergeMethod: String? }; var configuration: C? }
        var data: D
    }
    guard let page = try? JSONDecoder().decode(Page.self, from: Data(r.out.utf8)) else { return .unreadable("unreadable answer") }
    guard let queue = page.data.repository.mergeQueue else { return .none }
    // Any queue holds the merge; the method is kept only to name it.
    return .method(queue.configuration?.mergeMethod ?? "an unknown method")
}

/// `cherry-flow automerge <owner/repo>#<n> --head <sha> --single-pr on|off [--base <branch>]`: the dispatcher's way in.
/// `--head` is the full lowercase OID GitHub reports, never an abbreviation. Prints the card line. Exit 0 when merged, 1 when nothing merged, 2 on wrong use (nothing runs).
public func runAutomergeCommand(_ args: [String], runner: any CommandRunner, ledger: AutomergeLedger) -> (code: Int32, output: String) {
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
          let head = options["--head"], head.wholeMatch(of: /[0-9a-f]{40}|[0-9a-f]{64}/) != nil,
          let mode = options["--single-pr"], mode == "on" || mode == "off" else { return (2, usage) }
    let out = taskAutomerge(repo: String(m.1), number: number, expectedHead: head, singlePR: mode == "on", base: options["--base"], runner: runner, ledger: ledger)
    return (out.merged ? 0 : 1, out.line ?? "Single PR: off, so task PRs are not automerged.")
}

// MARK: - The record of merges this command sent

/// The merges `taskAutomerge` sent, per PR and head, kept until one is confirmed or refused. Only a PR found here may have
/// its `Automerged:` line recovered by a later run.
public protocol AutomergeLedger: Sendable {
    /// False when the attempt could not be recorded; then nothing is merged.
    func mark(repo: String, number: Int, head: String) -> Bool
    func has(repo: String, number: Int, head: String) -> Bool
    func clear(repo: String, number: Int, head: String)
}

private func ledgerKey(_ repo: String, _ number: Int, _ head: String) -> String {
    repo.replacingOccurrences(of: "/", with: "__") + "#\(number)@\(head)"
}

/// In memory, for tests and one-off runs.
public final class MemoryAutomergeLedger: AutomergeLedger, @unchecked Sendable {
    private var keys: Set<String> = []
    private let lock = NSLock()
    public init() {}
    public func mark(repo: String, number: Int, head: String) -> Bool { lock.withLock { _ = keys.insert(ledgerKey(repo, number, head)) }; return true }
    public func has(repo: String, number: Int, head: String) -> Bool { lock.withLock { keys.contains(ledgerKey(repo, number, head)) } }
    public func clear(repo: String, number: Int, head: String) { lock.withLock { _ = keys.remove(ledgerKey(repo, number, head)) } }
}

/// One empty file per attempt in `folder`, so the record outlives the process.
public struct FileAutomergeLedger: AutomergeLedger {
    public var folder: URL
    public init(folder: URL) { self.folder = folder }
    private func file(_ repo: String, _ number: Int, _ head: String) -> URL { folder.appendingPathComponent(ledgerKey(repo, number, head)) }
    public func mark(repo: String, number: Int, head: String) -> Bool {
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data().write(to: file(repo, number, head))
            return true
        } catch { return false }
    }
    public func has(repo: String, number: Int, head: String) -> Bool { FileManager.default.fileExists(atPath: file(repo, number, head).path) }
    public func clear(repo: String, number: Int, head: String) { try? FileManager.default.removeItem(at: file(repo, number, head)) }
}
