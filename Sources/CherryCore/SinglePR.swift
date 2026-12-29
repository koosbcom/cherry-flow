import Foundation

// The single PR per repo: a draft from `feature/<slug>` to the repo's default branch that stays open until the production
// rollout. Each finished task adds its section to the body. Nothing here merges, approves or marks the PR ready; the
// rollout card (D2) runs `gh pr ready` and the merge. The body goes to GitHub and stays English
// (Tests/CherryCoreTests/Fixtures/machine-read/SinglePR.txt).

/// One commit of a task PR.
public struct SinglePRCommit: Equatable, Sendable {
    public var sha: String
    public var subject: String
    public init(sha: String, subject: String) { self.sha = sha; self.subject = subject }
}

/// One finished task, as the single PR's body lists it.
public struct SinglePRTask: Equatable, Sendable {
    public var card: String
    public var title: String
    public var pr: URL?
    public var commits: [SinglePRCommit]
    /// Rounds of agent review the task PR went through.
    public var reviews: Int?
    public var verdict: String?
    public init(card: String, title: String, pr: URL?, commits: [SinglePRCommit], reviews: Int?, verdict: String?) {
        self.card = card; self.title = title; self.pr = pr; self.commits = commits; self.reviews = reviews; self.verdict = verdict
    }
}

/// An open PR as `gh pr list` reports it.
public struct SinglePRInfo: Equatable, Sendable, Decodable {
    public var number: Int
    public var url: URL
    public var headRefOid: String
    public var isDraft: Bool
    public init(number: Int, url: URL, headRefOid: String, isDraft: Bool) {
        self.number = number; self.url = url; self.headRefOid = headRefOid; self.isDraft = isDraft
    }
}

/// A `gh` call that failed. `command` is the argument list, so a log can show what ran.
public enum SinglePRError: Error, Equatable, Sendable {
    /// `gh` exited non-zero.
    case gh(command: [String], status: Int32, message: String)
    /// `gh` exited 0 but its output could not be read.
    case unreadable(command: [String], output: String)
}

private let here = FileManager.default.temporaryDirectory

/// On the Mac, `Process` decomposes accented arguments, and GitHub then finds no branch named `feature/decisões`.
/// The live runner's commands go through `ProcessInputRunner`, which passes every argument byte for byte.
private func runExactly(_ command: [String], _ runner: any CommandRunner) -> CommandResult {
    #if os(macOS) || os(Linux)
    if let live = runner as? ProcessRunner {
        return ProcessInputRunner(environment: live.environment).run(command, input: Data(), in: here)
    }
    #endif
    return runner.run(command, in: here)
}

/// Runs one `gh` command and returns its standard output, or throws when it exits non-zero.
private func gh(_ args: [String], _ runner: any CommandRunner) throws -> String {
    let command = ["gh"] + args
    let r = runExactly(command, runner)
    guard r.status == 0 else {
        let message = r.err.trimmingCharacters(in: .whitespacesAndNewlines)
        throw SinglePRError.gh(command: command, status: r.status, message: message.isEmpty ? r.out : message)
    }
    return r.out
}

private func decode<T: Decodable>(_ type: T.Type, _ out: String, _ args: [String]) throws -> T {
    do { return try JSONDecoder().decode(type, from: Data(out.utf8)) } catch {
        throw SinglePRError.unreadable(command: ["gh"] + args, output: out)
    }
}

/// Writes `body` to a fresh temporary file, hands its path to `use`, and removes the file afterwards.
private func withBodyFile<T>(_ body: String, _ use: (String) throws -> T) throws -> T {
    let file = here.appendingPathComponent("cherry-single-pr-\(UUID().uuidString).md")
    try Data(body.utf8).write(to: file)
    defer { try? FileManager.default.removeItem(at: file) }
    return try use(file.path)
}

/// The open PR whose head is `branch` in `repo`, or nil when there is none.
public func singlePRFind(repo: String, branch: String, runner: any CommandRunner) throws -> SinglePRInfo? {
    let args = ["pr", "list", "--repo", repo, "--head", branch, "--state", "open", "--json", "number,url,headRefOid,isDraft"]
    return try decode([SinglePRInfo].self, try gh(args, runner), args).first
}

/// The URL of the single PR for `branch`, opening it as a draft against the repo's default branch when none is open.
/// Called again with the PR open, it creates nothing.
public func singlePREnsure(repo: String, branch: String, feature: String, body: String, runner: any CommandRunner) throws -> URL {
    if let open = try singlePRFind(repo: repo, branch: branch, runner: runner) { return open.url }
    struct View: Decodable { struct Ref: Decodable { var name: String }; var defaultBranchRef: Ref }
    let viewArgs = ["repo", "view", repo, "--json", "defaultBranchRef"]
    let base = try decode(View.self, try gh(viewArgs, runner), viewArgs).defaultBranchRef.name
    guard !base.isEmpty else { throw SinglePRError.unreadable(command: ["gh"] + viewArgs, output: "") }
    return try withBodyFile(body) { path in
        let args = ["pr", "create", "--repo", repo, "--draft", "--base", base, "--head", branch, "--title", feature, "--body-file", path]
        let out = try gh(args, runner)
        // gh prints the new PR's URL as its last line.
        let line = out.split(whereSeparator: \.isNewline).last.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        guard line.hasPrefix("http"), let url = URL(string: line) else { throw SinglePRError.unreadable(command: ["gh"] + args, output: out) }
        return url
    }
}

/// `gh pr view --json commits` returns at most this many commits.
let singlePRViewCommitLimit = 100

/// The commits of one task PR, oldest first, each with the whole first line of its message as the subject.
public func singlePRTaskCommits(repo: String, pr: Int, runner: any CommandRunner) throws -> [SinglePRCommit] {
    struct View: Decodable { struct C: Decodable { var oid: String; var messageHeadline: String }; var commits: [C] }
    let args = ["pr", "view", String(pr), "--repo", repo, "--json", "commits"]
    let commits = try decode(View.self, try gh(args, runner), args).commits
    // A full batch may hide more commits, and GitHub cuts a long headline with "…" (a real "…" looks the same), so in
    // either case read every whole message, page by page.
    if commits.count >= singlePRViewCommitLimit || commits.contains(where: { $0.messageHeadline.hasSuffix("…") }) {
        return try allTaskCommits(repo: repo, pr: pr, runner: runner)
    }
    return commits.map { SinglePRCommit(sha: $0.oid, subject: $0.messageHeadline) }
}

private func firstLine(_ message: String) -> String {
    message.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
}

/// Every commit of a task PR through GraphQL, 100 at a time, with the whole message.
private func allTaskCommits(repo: String, pr: Int, runner: any CommandRunner) throws -> [SinglePRCommit] {
    struct Page: Decodable {
        struct D: Decodable { var repository: R }
        struct R: Decodable { var pullRequest: P }
        struct P: Decodable { var commits: Cs }
        struct Cs: Decodable { var pageInfo: Info; var nodes: [N] }
        struct Info: Decodable { var hasNextPage: Bool; var endCursor: String? }
        struct N: Decodable { var commit: C }
        struct C: Decodable { var oid: String; var message: String }
        var data: D
    }
    let parts = repo.split(separator: "/", maxSplits: 1).map(String.init)
    guard parts.count == 2 else { throw SinglePRError.unreadable(command: ["gh", "api", "graphql"], output: repo) }
    let query = "query($owner:String!,$name:String!,$number:Int!,$after:String){repository(owner:$owner,name:$name){pullRequest(number:$number){commits(first:100,after:$after){pageInfo{hasNextPage endCursor} nodes{commit{oid message}}}}}}"
    var out: [SinglePRCommit] = [], after: String? = nil
    repeat {
        var args = ["api", "graphql", "-f", "query=\(query)", "-f", "owner=\(parts[0])", "-f", "name=\(parts[1])", "-F", "number=\(pr)"]
        // -f keeps owner and name strings (a repo named `123` stays a String!); -F makes the number an Int.
        if let after { args += ["-f", "after=\(after)"] }
        let commits = try decode(Page.self, try gh(args, runner), args).data.repository.pullRequest.commits
        out += commits.nodes.map { SinglePRCommit(sha: $0.commit.oid, subject: firstLine($0.commit.message)) }
        // Stop when GitHub says there is no next page, or gives no cursor to reach it.
        after = commits.pageInfo.hasNextPage ? commits.pageInfo.endCursor : nil
    } while after != nil
    return out
}

/// Replaces the single PR's body.
public func singlePRUpdateBody(repo: String, number: Int, body: String, runner: any CommandRunner) throws {
    try withBodyFile(body) { path in
        _ = try gh(["pr", "edit", String(number), "--repo", repo, "--body-file", path], runner)
    }
}

/// The single PR's body: one section per task in the order they finished, then the line that keeps it unmerged.
public func singlePRBody(feature: String, branch: String, tasks: [SinglePRTask]) -> String {
    func line(_ text: String) -> String { text.split(whereSeparator: \.isNewline).first.map(String.init) ?? "" }
    var out = ["# \(line(feature))", "", "Single PR for `\(branch)`. One section per task, in the order the tasks finished.", ""]
    if tasks.isEmpty { out += ["No task has finished yet.", ""] }
    for task in tasks {
        out.append("## \(line(task.card)): \(line(task.title))")
        out.append("")
        out.append("- Task PR: " + (task.pr.map { $0.absoluteString } ?? "none"))
        if task.commits.isEmpty {
            out.append("- Commits: none")
        } else {
            out.append("- Commits:")
            out += task.commits.map { "  - `\(String($0.sha.prefix(7)))` \(line($0.subject))" }
        }
        var review = "- Agent review: "
        if let n = task.reviews { review += n == 1 ? "1 round" : "\(n) rounds" } else { review += "not recorded" }
        if let verdict = task.verdict.map(line), !verdict.isEmpty { review += ", verdict \(verdict)" }
        out.append(review)
        out.append("")
    }
    out.append("Merge only at the production rollout.")
    return out.joined(separator: "\n") + "\n"
}
