import Foundation

// CF-372: the real GitHubPRs port. Each call runs gh with the same arguments as the Node dispatcher's ghCli.
// The caller passes gh's full path from ToolPaths and a runner whose environment is ToolPaths.childEnvironment().

public enum GHError: Error, Equatable, CustomStringConvertible {
    /// gh is in none of the folders ToolPaths looks in.
    case notFound
    case failed(command: String, status: Int32, err: String)
    case badJSON(command: String)
    public var description: String {
        switch self {
        case .notFound: "gh not found"
        case .failed(let c, let s, let e): "\(c) exited \(s): \(e.trimmingCharacters(in: .whitespacesAndNewlines))"
        case .badJSON(let c): "\(c) printed JSON that could not be read"
        }
    }
}

/// One check run of a commit, from `gh api …/check-runs`. `conclusion` is nil while it runs.
public struct CommitCheck: Equatable, Sendable {
    public var name: String
    public var status: String
    public var conclusion: String?
    public init(name: String, status: String, conclusion: String? = nil) { self.name = name; self.status = status; self.conclusion = conclusion }
}

public struct GHPullRequests: GitHubPRs {
    /// gh's full path, nil when ToolPaths found none: every call then throws `GHError.notFound` (checks give an empty list).
    public let gh: String?
    public let runner: CommandRunner
    public let dir: URL

    public init(gh: String?, runner: CommandRunner, dir: URL = FileManager.default.temporaryDirectory) {
        self.gh = gh; self.runner = runner; self.dir = dir
    }

    public func pr(_ url: String) async throws -> PRInfo {
        let wire: PRWire = try decode(try run(["pr", "view", url, "--json", "number,state,headRefOid,additions,deletions,files,changedFiles,mergedAt,isDraft,baseRefName,mergeCommit"]), "gh pr view")
        return PRInfo(number: wire.number, state: wire.state, baseRef: wire.baseRefName ?? "", headSha: wire.headRefOid ?? "", isDraft: wire.isDraft ?? false,
                      additions: wire.additions ?? 0, deletions: wire.deletions ?? 0, changedFiles: wire.changedFiles ?? 0,
                      files: (wire.files ?? []).map { PRFile(path: $0.path, additions: $0.additions, deletions: $0.deletions) },
                      mergedAt: wire.mergedAt.flatMap(parseGHDate), mergeCommit: wire.mergeCommit?.oid)
    }

    public func checks(_ url: String, requiredOnly: Bool) async throws -> [PRCheck] {
        requiredOnly ? lenientChecks(["pr", "checks", url, "--required", "--json", "name,bucket"]) : try await allChecks(url)
    }

    /// Every check on the PR, required or not.
    public func allChecks(_ url: String) async throws -> [PRCheck] {
        lenientChecks(["pr", "checks", url, "--json", "name,bucket"])
    }

    /// Every check run on a commit, all pages of `--slurp` in one list.
    public func commitChecks(repo: String, head: String) async throws -> [CommitCheck] {
        let pages: [CheckRunsPage] = try decode(try run(["api", "--paginate", "--slurp", "repos/\(repo)/commits/\(head)/check-runs?filter=all&per_page=100"]), "gh api check-runs")
        return pages.flatMap { $0.check_runs }.map { CommitCheck(name: $0.name, status: $0.status, conclusion: $0.conclusion) }
    }

    public func merge(_ url: String, head: String, method: MergeMethod) async throws {
        _ = try run(["pr", "merge", url, "--\(method.rawValue)", "--match-head-commit=\(head)"])
    }

    /// Squash-merges at the head that was evaluated, as Node's `merge(url, sha)`.
    public func merge(url: String, sha: String) async throws {
        try await merge(url, head: sha, method: .squash)
    }

    public func reviews(_ url: String) async throws -> PRReviews {
        let wire: ReviewsWire = try decode(try run(["pr", "view", url, "--json", "reviews,headRefOid,state,mergeable"]), "gh pr view")
        return PRReviews(state: wire.state, headSha: wire.headRefOid ?? "", mergeable: wire.mergeable ?? "UNKNOWN",
                         reviews: (wire.reviews ?? []).map { PRReview(author: $0.author?.login ?? "", state: $0.state, commit: $0.commit?.oid) })
    }

    /// Reruns the failed jobs of each workflow run behind a failing check, once per run.
    public func rerunFailed(_ url: String) async throws -> Int {
        guard let gh, let repo = firstMatch(#"github\.com/([\w.-]+/[\w.-]+)/pull"#, in: url) else { return 0 }
        let rows: [CheckLink] = lenient(["pr", "checks", url, "--json", "bucket,link"]) ?? []
        var ids: [String] = []
        for row in rows where row.bucket == "fail" {
            if let id = firstMatch(#"/actions/runs/(\d+)"#, in: row.link ?? ""), !ids.contains(id) { ids.append(id) }
        }
        // A rerun that fails is not an error, as in Node: the next wait sees the checks again.
        for id in ids { _ = runner.run([gh, "run", "rerun", id, "--failed", "--repo", repo], in: dir) }
        return ids.count
    }

    // MARK: - gh

    private func run(_ args: [String]) throws -> String {
        guard let gh else { throw GHError.notFound }
        let result = runner.run([gh] + args, in: dir)
        guard result.status == 0 else { throw GHError.failed(command: "gh " + args.prefix(2).joined(separator: " "), status: result.status, err: result.err) }
        return result.out
    }

    /// `gh pr checks` exits non-zero when a check failed or none exist; read whatever JSON it printed, else nothing.
    private func lenient<T: Decodable>(_ args: [String]) -> T? {
        guard let gh else { return nil }
        let out = runner.run([gh] + args, in: dir).out
        return try? JSONDecoder().decode(T.self, from: Data((out.isEmpty ? "[]" : out).utf8))
    }

    private func lenientChecks(_ args: [String]) -> [PRCheck] {
        let rows: [CheckRow] = lenient(args) ?? []
        return rows.map { PRCheck(name: $0.name ?? "", bucket: $0.bucket ?? "") }
    }

    private func decode<T: Decodable>(_ out: String, _ command: String) throws -> T {
        do { return try JSONDecoder().decode(T.self, from: Data(out.utf8)) } catch { throw GHError.badJSON(command: command) }
    }
}

private func firstMatch(_ pattern: String, in text: String) -> String? {
    guard let re = try? NSRegularExpression(pattern: pattern),
          let m = re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)), m.numberOfRanges > 1,
          let r = Range(m.range(at: 1), in: text) else { return nil }
    return String(text[r])
}

private func parseGHDate(_ s: String) -> Date? {
    let f = ISO8601DateFormatter()
    if let d = f.date(from: s) { return d }
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return f.date(from: s)
}

// What gh prints, field for field.
private struct Oid: Decodable { var oid: String }
private struct PRWire: Decodable {
    struct File: Decodable { var path: String; var additions: Int?; var deletions: Int? }
    var number: Int
    var state: String
    var headRefOid: String?
    var additions: Int?
    var deletions: Int?
    var files: [File]?
    var changedFiles: Int?
    var mergedAt: String?
    var isDraft: Bool?
    var baseRefName: String?
    var mergeCommit: Oid?
}
private struct ReviewsWire: Decodable {
    struct Review: Decodable { struct Author: Decodable { var login: String }; var author: Author?; var state: String; var commit: Oid? }
    var reviews: [Review]?
    var headRefOid: String?
    var state: String
    var mergeable: String?
}
private struct CheckRow: Decodable { var name: String?; var bucket: String? }
private struct CheckLink: Decodable { var bucket: String?; var link: String? }
private struct CheckRunsPage: Decodable {
    struct Run: Decodable { var name: String; var status: String; var conclusion: String? }
    var check_runs: [Run]
}
