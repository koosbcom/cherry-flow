import Foundation

// CF-463: with release on, every PR merged into a repo's base after `releaseSince` is due one release, whether it came
// from a standalone card, a delivery's task or a merge made outside the app. A merge is keyed by its repo and sha, not by a
// card, so the jobs of CF-412 and CF-414 and this one never release the same merge twice: the ledger remembers each merge,
// and a release GitHub already has on the sha is written to the ledger instead of making a job. Direct pushes to the base
// and merges into any other branch make no job. Every line goes to `gh` or the ledger, so it stays English.

/// A repo of a project and the branch its releases follow: `AddedRepo.baseBranch`, or nil to ask GitHub for the default.
public struct ReleaseRepo: Equatable, Hashable, Sendable {
    public var repo: String
    public var base: String?
    public init(repo: String, base: String?) { self.repo = repo; self.base = base }
}

/// One PR merged into a base (named apart from the risk gate's `MergedPR`), as `gh pr list --json number,title,body,mergeCommit,mergedAt` gives it.
public struct BaseMergedPR: Equatable, Sendable {
    public var number: Int
    public var title: String
    public var body: String
    public var mergeSha: String
    public var mergedAt: Date
    public init(number: Int, title: String, body: String, mergeSha: String, mergedAt: Date) {
        self.number = number; self.title = title; self.body = body; self.mergeSha = mergeSha; self.mergedAt = mergedAt
    }
}

/// One merge into a base that has no release yet.
public struct MergeReleaseJob: Equatable, Sendable {
    public var project: String
    public var repo: String
    public var base: String
    public var number: Int
    public var title: String
    public var body: String
    public var mergeSha: String
    public var mergedAt: Date
    public var releaseSince: Date
    public init(project: String, repo: String, base: String, pr: BaseMergedPR, releaseSince: Date) {
        self.project = project; self.repo = repo; self.base = base; self.number = pr.number; self.title = pr.title; self.body = pr.body
        self.mergeSha = pr.mergeSha; self.mergedAt = pr.mergedAt; self.releaseSince = releaseSince
    }
    /// The merge's key in the ledger.
    public var key: String { ReleaseMergeLedger.key(repo: repo, sha: mergeSha) }
}

/// `release-merges.json`: `{"<owner/repo lower-cased>@<sha>": "<tag>" | "not released: <why>"}`. Each merge's outcome, so a
/// merge is never released twice.
public struct ReleaseMergeLedger: Equatable, Sendable {
    public var entries: [String: String]
    public init(entries: [String: String] = [:]) { self.entries = entries }

    public static func key(repo: String, sha: String) -> String { repo.lowercased() + "@" + sha.lowercased() }

    public func value(repo: String, sha: String) -> String? { entries[Self.key(repo: repo, sha: sha)] }

    /// `value` is the release's tag, or `not released: <why>`.
    public mutating func record(repo: String, sha: String, value: String) { entries[Self.key(repo: repo, sha: sha)] = value }

    /// A missing or unreadable file reads as empty, never an error.
    public static func load(url: URL) -> ReleaseMergeLedger {
        guard let data = try? Data(contentsOf: url), let entries = try? JSONDecoder().decode([String: String].self, from: data) else {
            return ReleaseMergeLedger()
        }
        return ReleaseMergeLedger(entries: entries)
    }

    /// Writes the whole ledger atomically, creating the folder if needed.
    public func save(url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(entries).write(to: url, options: .atomic)
    }
}

/// The one default place of the ledger, next to `project-rules.json`.
public func releaseMergesURL(home: URL) -> URL {
    home.appendingPathComponent("Library/Application Support/Cherry Flow/release-merges.json")
}

/// When the project's release rule took effect, or nil while it is off.
public func ruleActive(_ rule: ProjectRules?) -> Date? {
    guard let rule, rule.release else { return nil }
    return rule.releaseSince
}

/// The repo's base: `base` when known, else GitHub's default branch; nil when `gh` cannot say.
public func releaseBase(repo: String, base: String?, runner: any CommandRunner) -> String? {
    if let base = base?.trimmingCharacters(in: .whitespaces), !base.isEmpty { return base }
    struct View: Decodable { struct Ref: Decodable { var name: String }; var defaultBranchRef: Ref? }
    let view = runner.run(["gh", "repo", "view", repo, "--json", "defaultBranchRef"], in: mergesDir)
    guard view.status == 0, let name = (try? JSONDecoder().decode(View.self, from: Data(view.out.utf8)))?.defaultBranchRef?.name,
          !name.isEmpty else { return nil }
    return name
}

/// The PRs merged into `base` of `repo` since `since`, oldest merge first; nil when `gh` cannot be read. Only PRs: a push
/// straight to the base is not in the list. PRs without a full merge sha or date are left out.
public func mergedPRs(repo: String, base: String, since: Date, runner: any CommandRunner) -> [BaseMergedPR]? {
    let list = runner.run(["gh", "pr", "list", "--repo", repo, "--base", base, "--state", "merged",
                           "--search", "merged:>=\(isoDate(since))", "--json", "number,title,body,mergeCommit,mergedAt",
                           "--limit", "100"], in: mergesDir)
    struct Row: Decodable {
        struct Commit: Decodable { var oid: String }
        var number: Int; var title: String?; var body: String?; var mergeCommit: Commit?; var mergedAt: String?
    }
    guard list.status == 0, let rows = try? JSONDecoder().decode([Row].self, from: Data(list.out.utf8)) else { return nil }
    return rows.compactMap { row -> BaseMergedPR? in
        guard let sha = row.mergeCommit?.oid.lowercased(), sha.wholeMatch(of: /[0-9a-f]{40}/) != nil,
              let at = row.mergedAt.flatMap(mergeDate), at >= since else { return nil }
        return BaseMergedPR(number: row.number, title: row.title ?? "", body: row.body ?? "", mergeSha: sha, mergedAt: at)
    }.sorted { $0.mergedAt != $1.mergedAt ? $0.mergedAt < $1.mergedAt : $0.number < $1.number }
}

/// How many of the newest releases are checked for a target on a due merge.
let recentReleaseCount = 20

/// The tag of a recent release that sits on one of `shas`, by sha; nil when the releases cannot be read. A release names its
/// commit in `targetCommitish`, or names a branch there (made from the branch's head): then its tag's commit says.
func releasedShas(repo: String, shas: Set<String>, runner: any CommandRunner) -> [String: String]? {
    struct Tag: Decodable { var tagName: String }
    struct Target: Decodable { var targetCommitish: String }
    let list = runner.run(["gh", "release", "list", "--repo", repo, "--json", "tagName", "--limit", "\(recentReleaseCount)"], in: mergesDir)
    guard list.status == 0, let tags = try? JSONDecoder().decode([Tag].self, from: Data(list.out.utf8)) else { return nil }
    var found: [String: String] = [:]
    for tag in tags.map(\.tagName) {
        let view = runner.run(["gh", "release", "view", tag, "--repo", repo, "--json", "targetCommitish"], in: mergesDir)
        guard view.status == 0, let target = try? JSONDecoder().decode(Target.self, from: Data(view.out.utf8)) else { return nil }
        var commit = target.targetCommitish.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if commit.wholeMatch(of: /[0-9a-f]{40}/) == nil {
            let tagged = runner.run(["gh", "api", "repos/\(repo)/commits/\(tag)", "--jq", ".sha"], in: mergesDir)
            if tagged.status == 0 {
                commit = tagged.out.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            } else if !(tagged.err + tagged.out).contains("HTTP 404"), !(tagged.err + tagged.out).contains("HTTP 422") {
                return nil
            } // A draft's tag that does not exist yet sits on no commit.
        }
        if shas.contains(commit), found[commit] == nil { found[commit] = tag }
        if found.count == shas.count { break }
    }
    return found
}

/// The merges due a release, oldest merge first: for each project with release on, each repo's PRs merged into its base
/// since that project's `releaseSince`, without an entry in the ledger. A merge a recent release already sits on goes into
/// the ledger with that tag instead. One job per merge (`repo.lowercased()@sha`), even when two PRs or two projects name
/// it; the first project in name order keeps it. A repo whose base, PRs or releases cannot be read makes no job this time.
/// A project with release off runs no `gh`. `repos` maps a project to its repos (`projectRepos`).
public func dueMergeReleases(rules: ProjectRulesBook, repos: [String: [ReleaseRepo]], ledger: inout ReleaseMergeLedger,
                             runner: any CommandRunner) -> [MergeReleaseJob] {
    var jobs: [MergeReleaseJob] = []
    var keys: Set<String> = []
    var bases: [String: String?] = [:]
    for project in repos.keys.sorted() {
        guard let since = ruleActive(rules[project]) else { continue }
        for r in repos[project] ?? [] {
            let id = r.repo.lowercased()
            let base: String?
            if let known = bases[id] { base = known } else { base = releaseBase(repo: r.repo, base: r.base, runner: runner); bases[id] = base }
            guard let base, let prs = mergedPRs(repo: r.repo, base: base, since: since, runner: runner) else { continue }
            var open: [BaseMergedPR] = []
            for pr in prs {
                let key = ReleaseMergeLedger.key(repo: r.repo, sha: pr.mergeSha)
                guard ledger.entries[key] == nil, !keys.contains(key), !open.contains(where: { $0.mergeSha == pr.mergeSha }) else { continue }
                open.append(pr)
            }
            guard !open.isEmpty, let released = releasedShas(repo: r.repo, shas: Set(open.map(\.mergeSha)), runner: runner) else { continue }
            for pr in open {
                if let tag = released[pr.mergeSha] {
                    ledger.record(repo: r.repo, sha: pr.mergeSha, value: tag)
                } else {
                    let job = MergeReleaseJob(project: project, repo: r.repo, base: base, pr: pr, releaseSince: since)
                    keys.insert(job.key)
                    jobs.append(job)
                }
            }
        }
    }
    return jobs.enumerated().sorted { a, b in
        a.element.mergedAt != b.element.mergedAt ? a.element.mergedAt < b.element.mergedAt : a.offset < b.offset
    }.map(\.element)
}

private func isoDate(_ date: Date) -> String {
    let f = ISO8601DateFormatter()
    f.timeZone = TimeZone(identifier: "UTC")
    return f.string(from: date)
}

/// GitHub's dates: ISO 8601, with or without fractions of a second.
private func mergeDate(_ text: String) -> Date? {
    let plain = ISO8601DateFormatter(), fractional = ISO8601DateFormatter()
    fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return plain.date(from: text) ?? fractional.date(from: text)
}

private let mergesDir = FileManager.default.temporaryDirectory
