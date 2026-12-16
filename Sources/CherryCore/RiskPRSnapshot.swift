import Foundation

// One read of everything the risk evaluation needs from a PR, through `gh`, plus the request and output types that
// form the risk CLI's contract. This file only reads: nothing here writes to GitHub or to disk.

/// What the risk CLI is asked to do. The JSON keys are the property names and stay stable.
public struct RiskRequest: Codable, Equatable, Sendable {
    public enum Mode: String, Codable, Equatable, Sendable, CaseIterable { case refresh, gate }
    public var mode: Mode
    /// The dispatcher folder that holds risk-state.json and risk-log.jsonl.
    public var dir: String
    public var overridesPath: String
    public var card: String
    public var prURL: String
    public var kind: RiskPRKind
    public var worktree: String?
    /// The head commit the reviewer verified; a merge happens only at this commit.
    public var verifiedHead: String?
    /// Whether auto-merge is allowed for this repo, when the caller already knows.
    public var allowed: Bool?
    public var judge: ResolvedPick?
    public var fallback: ResolvedPick?

    public init(mode: Mode, dir: String, overridesPath: String, card: String, prURL: String, kind: RiskPRKind,
                worktree: String? = nil, verifiedHead: String? = nil, allowed: Bool? = nil,
                judge: ResolvedPick? = nil, fallback: ResolvedPick? = nil) {
        self.mode = mode; self.dir = dir; self.overridesPath = overridesPath; self.card = card; self.prURL = prURL
        self.kind = kind; self.worktree = worktree; self.verifiedHead = verifiedHead; self.allowed = allowed
        self.judge = judge; self.fallback = fallback
    }

    private enum CodingKeys: String, CodingKey {
        case mode, dir, overridesPath, card, prURL, kind, worktree, verifiedHead, allowed, judge, fallback
    }
}

/// What the risk CLI answers. The JSON keys are the property names and stay stable.
public struct RiskOutput: Codable, Equatable, Sendable {
    public enum Action: String, Codable, Equatable, Sendable, CaseIterable { case none, merge, updatedBranch }
    /// What happened to the risk comment on the PR.
    public enum Comment: String, Codable, Equatable, Sendable, CaseIterable { case posted, edited, unchanged, off, retryLater, failed }

    public var decision: RiskDecision
    public var eligible: Bool
    public var action: Action
    public var head: String
    public var reasons: [String]
    public var cardText: String
    /// How many checks the PR has.
    public var checks: Int
    public var comment: Comment

    public init(decision: RiskDecision, eligible: Bool, action: Action, head: String, reasons: [String],
                cardText: String, checks: Int, comment: Comment) {
        self.decision = decision; self.eligible = eligible; self.action = action; self.head = head
        self.reasons = reasons; self.cardText = cardText; self.checks = checks; self.comment = comment
    }

    private enum CodingKeys: String, CodingKey { case decision, eligible, action, head, reasons, cardText, checks, comment }
}

/// A PR as the risk evaluation sees it at one head commit.
public struct PRSnapshot: Equatable, Sendable {
    /// `owner/repo`.
    public var repo: String
    public var number: Int
    public var title: String
    public var head: String
    public var base: String
    public var isDraft: Bool
    public var state: String
    /// Nil while GitHub is still working it out; never read nil as mergeable.
    public var mergeable: Bool?
    public var files: [String]
    public var diff: String
    public var checks: [PRCheck]
    /// Names of the checks branch protection requires.
    public var required: [String]
    /// Commits on the base branch that the head does not have.
    public var behindBy: Int

    public init(repo: String, number: Int, title: String, head: String, base: String, isDraft: Bool, state: String,
                mergeable: Bool?, files: [String], diff: String, checks: [PRCheck], required: [String], behindBy: Int) {
        self.repo = repo; self.number = number; self.title = title; self.head = head; self.base = base
        self.isDraft = isDraft; self.state = state; self.mergeable = mergeable; self.files = files; self.diff = diff
        self.checks = checks; self.required = required; self.behindBy = behindBy
    }
}

public enum RiskPRSnapshotError: Error, Equatable, Sendable {
    /// Not `https://github.com/<owner>/<repo>/pull/<n>`.
    case badURL(String)
    /// `gh` exited non-zero. `command` is the argument list, so a log can show what ran.
    case gh(command: [String], status: Int32, message: String)
    /// `gh` exited 0 but its output could not be read.
    case unreadable(command: [String], output: String)
}

/// `owner/repo` and the PR number from `https://github.com/<owner>/<repo>/pull/<n>`.
public func prRepoAndNumber(_ url: String) throws -> (repo: String, number: Int) {
    let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let u = URL(string: trimmed), u.scheme == "https", u.host?.lowercased() == "github.com" else {
        throw RiskPRSnapshotError.badURL(url)
    }
    let parts = u.path.split(separator: "/").map(String.init)
    guard parts.count == 4, parts[2] == "pull", !parts[0].isEmpty, !parts[1].isEmpty,
          let n = Int(parts[3]), n > 0, parts[3].allSatisfy(\.isASCII) else {
        throw RiskPRSnapshotError.badURL(url)
    }
    return ("\(parts[0])/\(parts[1])", n)
}

/// How many times `gh pr view` is read while `mergeable` is UNKNOWN, and the wait between reads.
let riskMergeableReads = 3
let riskMergeableWait: Double = 2

private let riskHere = FileManager.default.temporaryDirectory

private func riskGh(_ args: [String], _ runner: any CommandRunner) throws -> String {
    let command = ["gh"] + args
    let r = runner.run(command, in: riskHere)
    guard r.status == 0 else { throw ghFailure(command, r) }
    return r.out
}

private func ghFailure(_ command: [String], _ r: CommandResult) -> RiskPRSnapshotError {
    let message = r.err.trimmingCharacters(in: .whitespacesAndNewlines)
    return .gh(command: command, status: r.status, message: message.isEmpty ? r.out : message)
}

private func riskDecode<T: Decodable>(_ type: T.Type, _ out: String, _ args: [String]) throws -> T {
    do { return try JSONDecoder().decode(type, from: Data(out.utf8)) } catch {
        throw RiskPRSnapshotError.unreadable(command: ["gh"] + args, output: out)
    }
}

/// `gh pr checks` exits 1 when a check failed, 8 while some are pending, and 1 with "no checks reported" when there
/// are none. The JSON on stdout is still the answer in the first two cases; the last is an empty list.
private func riskChecks<T: Decodable>(_ args: [String], _ type: T.Type, _ runner: any CommandRunner) throws -> [T] {
    let command = ["gh"] + args
    let r = runner.run(command, in: riskHere)
    if r.status != 0 {
        if r.err.lowercased().contains("no checks reported") || r.err.lowercased().contains("no required checks reported") { return [] }
        guard (r.status == 1 || r.status == 8), let parsed = try? JSONDecoder().decode([T].self, from: Data(r.out.utf8)) else {
            throw ghFailure(command, r)
        }
        return parsed
    }
    if r.out.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return [] }
    return try riskDecode([T].self, r.out, args)
}

private struct RiskPRView: Decodable {
    var number: Int
    var title: String
    var headRefOid: String
    var baseRefName: String
    var isDraft: Bool
    var state: String
    var mergeable: String?

    /// MERGEABLE → true, CONFLICTING → false, UNKNOWN (or anything else) → nil.
    var isMergeable: Bool? {
        switch mergeable?.uppercased() {
        case "MERGEABLE": return true
        case "CONFLICTING": return false
        default: return nil
        }
    }
}

/// Reads the PR at `prURL` through `gh`. While GitHub still works out `mergeable`, reads the PR again, up to three
/// reads with `sleep(2)` between them; a `mergeable` still unknown stays nil. Throws before any `gh` call when the URL
/// is not a PR URL, and with the command and its stderr when a `gh` call fails.
public func readPRSnapshot(prURL: String, runner: any CommandRunner,
                           sleep: @Sendable (Double) async -> Void) async throws -> PRSnapshot {
    let (repo, number) = try prRepoAndNumber(prURL)

    let viewArgs = ["pr", "view", prURL, "--json", "number,title,headRefOid,baseRefName,isDraft,state,mergeable"]
    var view = try riskDecode(RiskPRView.self, try riskGh(viewArgs, runner), viewArgs)
    var reads = 1
    while view.isMergeable == nil && reads < riskMergeableReads {
        await sleep(riskMergeableWait)
        view = try riskDecode(RiskPRView.self, try riskGh(viewArgs, runner), viewArgs)
        reads += 1
    }

    // The file list comes from the files API, every page, never from the PR's text.
    let filesArgs = ["api", "--paginate", "repos/\(repo)/pulls/\(number)/files", "--jq", ".[].filename"]
    let files = try riskGh(filesArgs, runner).split(whereSeparator: \.isNewline)
        .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }

    let diff = try riskGh(["pr", "diff", prURL], runner)

    struct Check: Decodable { var name: String; var bucket: String }
    struct Name: Decodable { var name: String }
    let checksArgs = ["pr", "checks", prURL, "--json", "name,bucket"]
    let checks = try riskChecks(checksArgs, Check.self, runner).map { c -> PRCheck in
        // An unknown bucket is treated as pending, so it never counts as green.
        PRCheck(name: c.name, bucket: PRCheck.Bucket(rawValue: c.bucket.lowercased()) ?? .pending)
    }
    let required = try riskChecks(["pr", "checks", prURL, "--required", "--json", "name"], Name.self, runner).map(\.name)

    let base = view.baseRefName.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? view.baseRefName
    let compareArgs = ["api", "repos/\(repo)/compare/\(base)...\(view.headRefOid)", "--jq", ".behind_by"]
    let behindOut = try riskGh(compareArgs, runner)
    guard let behindBy = Int(behindOut.trimmingCharacters(in: .whitespacesAndNewlines)) else {
        throw RiskPRSnapshotError.unreadable(command: ["gh"] + compareArgs, output: behindOut)
    }

    return PRSnapshot(repo: repo, number: view.number, title: view.title, head: view.headRefOid, base: view.baseRefName,
                      isDraft: view.isDraft, state: view.state, mergeable: view.isMergeable, files: files, diff: diff,
                      checks: checks, required: required, behindBy: behindBy)
}
