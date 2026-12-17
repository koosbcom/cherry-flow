import Foundation

// CF-412: a standalone card (no Topic:, no stage, no promote) of a project with the release rule on, merged after the rule
// was turned on, gets one release. The app finds the due cards on each board refresh and runs one job at a time; a job reads
// the PR, asks an agent for the level and publishes. Every line goes to the card or to `gh`, so it stays English
// (ReleaseRule.txt).

/// One standalone card whose merge may need a release.
public struct ReleaseJob: Equatable, Hashable, Sendable {
    /// The card's id, which its comments are kept under.
    public var card: String
    public var shortLink: String
    public var project: String
    /// The card's repo, `owner/repo`: the only repo the release may go to.
    public var repo: String
    public var pr: URL
    /// Merges before this date never make a release.
    public var releaseSince: Date
    public init(card: String, shortLink: String, project: String, repo: String, pr: URL, releaseSince: Date) {
        self.card = card; self.shortLink = shortLink; self.project = project; self.repo = repo; self.pr = pr; self.releaseSince = releaseSince
    }
}

/// True when the card's text names no feature, stage or promote: a card made on its own.
public func isStandaloneCard(desc: String) -> Bool {
    desc.firstMatch(of: /(?m)^[ \t]*(Topic|Stage|Promote):/) == nil
}

/// The `owner/repo` of a GitHub pull request link, or nil.
public func pullRequestRepo(_ url: URL) -> String? {
    guard url.host?.lowercased() == "github.com" else { return nil }
    let parts = url.path.split(separator: "/")
    guard parts.count >= 4, parts[2] == "pull" else { return nil }
    return "\(parts[0])/\(parts[1])"
}

/// The cards in Done with a PR, standalone, of a project with release on, and without a `Released:` or `Not released:` line
/// for their repo yet. The PR must be in the card's repo. Whether it is merged, and when, is `runReleaseJob`'s to check.
public func dueStandaloneReleases(tasks: [TaskItem], rules: ProjectRulesBook, comments: [String: [TrelloComment]]) -> [ReleaseJob] {
    tasks.compactMap { task in
        guard task.list == .done, task.standalone, let pr = task.pr, let prRepo = pullRequestRepo(pr) else { return nil }
        let repo = task.repo ?? prRepo
        guard repo.lowercased() == prRepo.lowercased(),
              let rule = rules[task.project], rule.release, let since = rule.releaseSince else { return nil }
        let lines = (comments[task.id] ?? []).flatMap { parseReleaseLines($0.text) }
        let answered = lines.contains { line in
            switch line {
            case let .released(r, _, _), let .notReleased(r, _): return r.lowercased() == repo.lowercased()
            }
        }
        return answered ? nil : ReleaseJob(card: task.id, shortLink: task.shortLink, project: task.project, repo: repo, pr: pr, releaseSince: since)
    }
}

/// Runs one job: nil when there is nothing to do yet (the PR is not `MERGED`, or `gh` could not say) or ever (merged before
/// `releaseSince`); otherwise the one line for the card. In order: `gh pr view`, the latest release and the commits since
/// it, the agent's level (asked again once if its reply cannot be read), then `publishRelease` on the merge commit.
/// `ask` sends a prompt to the agent and returns its reply; the second call is the retry, on the same conversation.
public func runReleaseJob(_ job: ReleaseJob, runner: any CommandRunner, ask: @Sendable (String) async throws -> String,
                          lockFolder: URL = releaseLockFolder()) async -> String? {
    let repo = job.repo
    func notReleased(_ why: String) -> String { releaseLineText(.notReleased(repo: repo, why: why)) }

    // 1. Only a merge GitHub confirms, and only one made since the rule was turned on.
    let view = runner.run(["gh", "pr", "view", job.pr.absoluteString, "--json", "state,mergeCommit,mergedAt"], in: triggerDir)
    guard view.status == 0, let pr = mergedPR(view.out), pr.mergedAt >= job.releaseSince else { return nil }

    // 2. What the agent reads: the commits since the latest release, up to the merge.
    var base: String?
    let latest = runner.run(["gh", "api", "repos/\(repo)/releases/latest"], in: triggerDir)
    if latest.status == 0 {
        struct Latest: Decodable { var tag_name: String }
        guard let tag = (try? JSONDecoder().decode(Latest.self, from: Data(latest.out.utf8)))?.tag_name else {
            return notReleased("the latest release could not be read")
        }
        base = tag
    } else if !(latest.err + latest.out).contains("HTTP 404") {
        return notReleased(triggerError(latest))
    }
    let listed = runner.run(releaseCommitsCommand(repo: repo, base: base, head: pr.mergeSha), in: triggerDir)
    guard listed.status == 0 else { return notReleased(triggerError(listed)) }
    guard let range = parseReleaseCommits(listed.out) else { return notReleased("the commits since \(base ?? "the start") could not be read") }
    if range.isEmpty {
        // Nothing new since the latest release: it may be this merge's own, made by an earlier run whose line was lost.
        // With a semver tag on the sha, publishRelease returns that tag's release (or stops) before it would create one,
        // so the decision passed is never used.
        let tags = runner.run(["gh", "api", "repos/\(repo)/tags", "--paginate", "--jq", ".[] | .name + \" \" + .commit.sha"], in: triggerDir)
        guard tags.status == 0 else { return notReleased(triggerError(tags)) }
        let tagged = tags.out.split(whereSeparator: \.isNewline).contains { line in
            let parts = line.split(separator: " ")
            return parts.count == 2 && isReleaseSemver(String(parts[0])) && parts[1].lowercased() == pr.mergeSha
        }
        guard tagged else { return notReleased("no commits since \(base ?? "the start")") }
        return publishRelease(repo: repo, mergeSha: pr.mergeSha, decision: ReleaseDecision(level: .patch, why: "Already released.", commits: []),
                              floor: nil, runner: runner, lockFolder: lockFolder)
    }

    // 3. The level, read from the agent's reply; one more try with the problem named.
    let decision: ReleaseDecision
    do {
        switch parseReleaseDecision(try await ask(releaseLevelPrompt(repo: repo, previousTag: base, commits: range)), range: range) {
        case .success(let d): decision = d
        case .failure(let problem):
            guard case .success(let d) = parseReleaseDecision(try await ask(retryPrompt(problem)), range: range) else {
                return notReleased("the agent's level could not be read")
            }
            decision = d
        }
    } catch is CancellationError {
        return nil
    } catch {
        return notReleased("the agent could not be asked: \(error)")
    }

    // 4. The release on the merge commit, and its line.
    return publishRelease(repo: repo, mergeSha: pr.mergeSha, decision: decision, floor: releaseFloor(range), runner: runner, lockFolder: lockFolder)
}

/// A merged PR as `gh pr view --json state,mergeCommit,mergedAt` gives it; nil unless it is `MERGED` with a full sha and a date.
func mergedPR(_ json: String) -> (mergeSha: String, mergedAt: Date)? {
    struct View: Decodable { struct Commit: Decodable { var oid: String }; var state: String; var mergeCommit: Commit?; var mergedAt: String? }
    guard let view = try? JSONDecoder().decode(View.self, from: Data(json.utf8)), view.state == "MERGED",
          let sha = view.mergeCommit?.oid.lowercased(), sha.wholeMatch(of: /[0-9a-f]{40}/) != nil,
          let at = view.mergedAt.flatMap(githubDate) else { return nil }
    return (sha, at)
}

/// GitHub's dates: ISO 8601, with or without fractions of a second.
private func githubDate(_ text: String) -> Date? {
    let plain = ISO8601DateFormatter(), fractional = ISO8601DateFormatter()
    fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return plain.date(from: text) ?? fractional.date(from: text)
}

private let triggerDir = FileManager.default.temporaryDirectory

/// The first line `gh` printed about its failure.
private func triggerError(_ r: CommandResult) -> String {
    (r.err + "\n" + r.out).split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty }
        ?? "gh exited \(r.status)"
}
