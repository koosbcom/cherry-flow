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
    /// CF-414: the merge commit the card says the PR made (`Merged:` line). GitHub must say the same, or nothing is released.
    public var mergeSha: String?
    public init(card: String, shortLink: String, project: String, repo: String, pr: URL, releaseSince: Date, mergeSha: String? = nil) {
        self.card = card; self.shortLink = shortLink; self.project = project; self.repo = repo; self.pr = pr; self.releaseSince = releaseSince
        self.mergeSha = mergeSha
    }
    /// One job per card and repo: a delivery's prod card has one job for each repo it merged.
    public var key: String { releaseJobKey(card: card, repo: repo) }
}

/// The key of the job for `repo` on `card`.
public func releaseJobKey(card: String, repo: String) -> String { card + "\n" + repo.lowercased() }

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
/// for their repo yet. The card must name its repo (dispatcher state or `Repo:` line) and the PR must be in it. Whether the PR
/// is merged, and whether that was after `releaseSince`, is read from GitHub by `orderReleaseJobs` and `runReleaseJob`.
public func dueStandaloneReleases(tasks: [TaskItem], rules: ProjectRulesBook, comments: [String: [TrelloComment]]) -> [ReleaseJob] {
    tasks.compactMap { task in
        guard task.list == .done, task.standalone, let pr = task.pr, let prRepo = pullRequestRepo(pr) else { return nil }
        let named = [task.repo, task.cardRepo].compactMap { $0 }
        guard let repo = named.first, named.allSatisfy({ $0.lowercased() == prRepo.lowercased() }),
              let rule = rules[task.project], rule.release, let since = rule.releaseSince else { return nil }
        return hasReleaseLine(comments[task.id] ?? [], repo: repo) ? nil
            : ReleaseJob(card: task.id, shortLink: task.shortLink, project: task.project, repo: repo, pr: pr, releaseSince: since)
    }
}

/// True when a comment holds a `Released:` or `Not released:` line for `repo`.
public func hasReleaseLine(_ comments: [TrelloComment], repo: String) -> Bool {
    comments.flatMap { parseReleaseLines($0.text) }.contains { line in
        switch line {
        case let .released(r, _, _), let .notReleased(r, _): return r.lowercased() == repo.lowercased()
        }
    }
}

/// The jobs a refresh starts: every due job that is not already running. A job that returned nil is due again at once.
/// `running` holds job keys (`releaseJobKey`) or whole cards.
public func releaseJobsToRun(tasks: [TaskItem], rules: ProjectRulesBook, comments: [String: [TrelloComment]], running: Set<String>) -> [ReleaseJob] {
    dueStandaloneReleases(tasks: tasks, rules: rules, comments: comments).filter { !running.contains($0.key) && !running.contains($0.card) }
}

// MARK: - CF-414: a delivery's release

/// The delivery's prod stage of this round, if it has one that was not skipped.
public func deliveryProdStage(_ d: Deliverable) -> Stage? {
    d.stages.last { $0.kind == .prod && $0.decided != .skipped && $0.card != nil }
}

/// The jobs of a delivery whose prod stage card is in Done (`Stage: prod`, list Done) in a project with release on: one per
/// repo that merged, and none for a repo that already has a `Released:` or `Not released:` line on the prod card. With a
/// single PR the repos come from the `Merged: <owner/repo>#<n>@<sha>` lines (on the prod card, or in its kept stage note),
/// aimed at that merge sha; without one, from the promote cards of this round in Done with a PR in their repo: those that
/// wait for the round's local stage card, the latest done first when a repo has two. A `Merged:` line
/// or a merged promote with the prod card anywhere but Done makes nothing. `runReleaseJob` still checks each PR is `MERGED`.
public func dueDeliveryReleases(deliverable d: Deliverable, tasks: [TaskItem], comments: [String: [TrelloComment]], rules: ProjectRulesBook) -> [ReleaseJob] {
    guard let rule = rules[d.project], rule.release, let since = rule.releaseSince, let stage = deliveryProdStage(d),
          let prod = tasks.first(where: { $0.id == stage.card }), prod.list == .done, prod.stage == .prod else { return [] }
    let said = comments[prod.id] ?? []
    var jobs: [ReleaseJob] = []
    func add(_ repo: String, _ pr: URL, _ sha: String?) {
        guard !jobs.contains(where: { $0.repo.lowercased() == repo.lowercased() }), !hasReleaseLine(said, repo: repo) else { return }
        jobs.append(ReleaseJob(card: prod.id, shortLink: prod.shortLink, project: d.project, repo: repo, pr: pr, releaseSince: since, mergeSha: sha))
    }
    if d.isSinglePR {
        for ref in rolloutMerged(comments: said.map(\.text), stageNote: stage.note)?.merged ?? [] {
            if let url = canonicalGitHubPRURL(repo: ref.repo, number: ref.number) { add(ref.repo, url, ref.sha.lowercased()) }
        }
    } else {
        // A restart makes new promote cards that wait for the new local stage card; the old round's stay in Done.
        let local = d.stages.last { $0.kind == .local }?.card
        let localRefs = Set([local, local.flatMap { d.cards[$0]?.shortLink }].compactMap { $0?.lowercased() })
        let mine = { (t: TaskItem) in
            guard d.cards[t.id] != nil || (same(t.project, d.project) && t.topic.map { same($0, d.feature) } == true) else { return false }
            return localRefs.isEmpty || t.dependsOn.contains { localRefs.contains($0.lowercased()) }
        }
        let promotes = tasks.filter { $0.list == .done && $0.promote && mine($0) }
            .sorted { ($0.since ?? .distantPast) > ($1.since ?? .distantPast) }
        for t in promotes {
            guard let pr = t.pr, let prRepo = pullRequestRepo(pr) else { continue }
            let named = [t.repo, t.cardRepo].compactMap { $0 }
            guard named.allSatisfy({ $0.lowercased() == prRepo.lowercased() }) else { continue }
            add(named.first ?? prRepo, pr, nil)
        }
    }
    return jobs
}

/// The prod stage cards whose comments the release needs, by the id the delivery saved: those in Done (for the jobs and the
/// rows), and those gone from the board (archived) whose stage passed, for the rows already written. Whether release is on
/// does not matter: the rows show what the card says. A card still in another list waits.
public func deliveryReleaseCards(_ deliverables: [Deliverable], doneProd: Set<String>, onBoard: Set<String>) -> [String] {
    var cards: [String] = []
    for d in deliverables {
        guard let stage = deliveryProdStage(d), let card = stage.card, !cards.contains(card) else { continue }
        let passed = d.passed(stage) || !(stage.note ?? "").isEmpty
        if doneProd.contains(card) || (!onBoard.contains(card) && passed) { cards.append(card) }
    }
    return cards
}

private func same(_ a: String, _ b: String) -> Bool { a.trimmingCharacters(in: .whitespaces).lowercased() == b.trimmingCharacters(in: .whitespaces).lowercased() }

/// One repo's release as the Deliverables screen shows it.
public struct DeliveryReleaseRow: Equatable, Sendable {
    public var repo: String
    /// "Release <tag>" or "Not released: <why>", in the app's language (the reason stays as the card has it).
    public var text: String
    /// The release page, for a `Released:` line.
    public var url: URL?
    public var released: Bool { url != nil }
    public init(repo: String, text: String, url: URL?) { self.repo = repo; self.text = text; self.url = url }
}

/// The release lines on a delivery's prod card, one row per repo in the order they first appear: the first line of a repo
/// is the one that spent its attempt.
public func deliveryReleaseRows(comments: [String]) -> [DeliveryReleaseRow] {
    var rows: [DeliveryReleaseRow] = []
    for line in comments.flatMap(parseReleaseLines) {
        switch line {
        case let .released(repo, tag, url):
            guard !rows.contains(where: { $0.repo.lowercased() == repo.lowercased() }) else { continue }
            rows.append(DeliveryReleaseRow(repo: repo, text: coreText("Release %@", table: "ProjectRules", tag), url: URL(string: url)))
        case let .notReleased(repo, why):
            guard !rows.contains(where: { $0.repo.lowercased() == repo.lowercased() }) else { continue }
            rows.append(DeliveryReleaseRow(repo: repo, text: coreText("Not released: %@", table: "ProjectRules", why), url: nil))
        }
    }
    return rows
}

/// What GitHub says about the due jobs' PRs.
public struct ReleaseOrder: Equatable, Sendable {
    /// Merged since `releaseSince`, oldest merge first: the order their releases must go out in, so each release's range
    /// starts at the one before it.
    public var run: [ReleaseJob] = []
    /// Merged before `releaseSince`: never a release. A merge date does not change, so the app need not ask again.
    public var mergedBefore: [ReleaseJob] = []
    /// Not merged yet (open, queued, closed): due again on a later refresh.
    public var waiting: [ReleaseJob] = []
    /// Repos left out of this refresh because one of their PRs could not be read: the order of their merges is unknown,
    /// and a newer release made first would leave an older merge with no commits of its own.
    public var deferredRepos: Set<String> = []
}

/// Reads each due job's PR and orders the merged ones by `mergedAt`. Every job of a repo with a PR that could not be read
/// waits for a later refresh.
public func orderReleaseJobs(_ jobs: [ReleaseJob], runner: any CommandRunner) -> ReleaseOrder {
    var order = ReleaseOrder()
    var merged: [(job: ReleaseJob, at: Date, i: Int)] = []
    for (i, job) in jobs.enumerated() {
        let view = runner.run(prViewCommand(job), in: triggerDir)
        guard view.status == 0, let state = prState(view.out) else { order.deferredRepos.insert(job.repo.lowercased()); continue }
        if let pr = state.merged {
            if pr.mergedAt < job.releaseSince { order.mergedBefore.append(job) } else { merged.append((job, pr.mergedAt, i)) }
        } else {
            order.waiting.append(job)
        }
    }
    order.run = merged.sorted { $0.at != $1.at ? $0.at < $1.at : $0.i < $1.i }.map(\.job)
        .filter { !order.deferredRepos.contains($0.repo.lowercased()) }
    return order
}

/// Runs one job: nil when there is nothing to do yet (the PR is not `MERGED`, `gh` could not be read before anything was
/// published, or `stillDue` says the card or rule changed) or ever (merged before `releaseSince`); otherwise the one line
/// for the card. In order: `gh pr view`; a read-only pass of the publishing steps, which finds a release already on the
/// merge commit or reads the commits the publisher would ship; the agent's level for those commits (asked again once if its
/// reply cannot be read); then the publishing steps for real, which publish only if they read the same commits, and
/// otherwise go back to the agent about the new ones.
/// `ask` sends a prompt to the agent and returns its reply; later calls go to the same conversation.
/// `ledgerURL`: the merge ledger (`releaseMergesURL`) where a released merge's sha is written with its tag (CF-467).
public func runReleaseJob(_ job: ReleaseJob, runner: any CommandRunner, ask: @Sendable (String) async throws -> String,
                          stillDue: @Sendable () async -> Bool = { true }, lockFolder: URL = releaseLockFolder(),
                          ledgerURL: URL? = nil) async -> String? {
    await releaseCardJob(job, runner: runner, ask: ask, stillDue: stillDue, lockFolder: lockFolder) { sha, tag in
        // CF-467: the merge this card released goes into the merge ledger, so no merge job releases it again.
        if let ledgerURL { ReleaseMergeLedger.update(url: ledgerURL) { $0.record(repo: job.repo, sha: sha, value: tag) } }
    }
}

private func releaseCardJob(_ job: ReleaseJob, runner: any CommandRunner, ask: @Sendable (String) async throws -> String,
                            stillDue: @Sendable () async -> Bool, lockFolder: URL, released: (String, String) -> Void) async -> String? {
    let repo = job.repo
    func notReleased(_ why: String) -> String { releaseLineText(.notReleased(repo: repo, why: why)) }
    let notYet = PublishStop(line: .notReleased(repo: repo, why: "not decided yet"))

    // 1. Only a merge GitHub confirms, and only one made since the rule was turned on.
    let view = runner.run(prViewCommand(job), in: triggerDir)
    guard view.status == 0, let pr = mergedPR(view.out), pr.mergedAt >= job.releaseSince else { return nil }
    // CF-414: the merge the prod card names is the one released; GitHub saying another means the line is wrong.
    // The line may abbreviate the sha (7 to 40 hex); the release always targets GitHub's full one.
    if let sha = job.mergeSha?.lowercased(), sha.count < 7 || !pr.mergeSha.hasPrefix(sha) {
        return notReleased("GitHub's merge commit \(pr.mergeSha) is not \(sha) from the Merged: line")
    }

    var asked = 0
    while true {
        // 2. Read-only: the publishing steps stop where they would decide, so nothing is created here.
        var shipping: [ReleaseCommit]?
        let probe = publish(repo: repo, mergeSha: pr.mergeSha, runner: runner, lockFolder: lockFolder) { range in
            shipping = range
            return .failure(notYet)
        }
        guard let range = shipping else {
            // They stopped before deciding: a release already on the merge (an earlier run whose line was lost), a tag
            // there without a release, or a read that failed, which is tried again on the next refresh.
            switch probe {
            case let .released(_, tag, _): released(pr.mergeSha, tag); return releaseLineText(probe)
            case let .notReleased(_, why) where why.hasPrefix("tag ") && why.hasSuffix(" without a release"): return releaseLineText(probe)
            case .notReleased: return nil
            }
        }
        guard let base = latestReleaseTag(repo: repo, runner: runner) else { return nil }
        guard !range.isEmpty else { return notReleased("no commits since \(base ?? "the start")") }
        guard asked < releaseRangeRounds else { return notReleased("the latest release kept changing while the agent chose the level") }
        asked += 1

        // 3. The agent's level for exactly these commits.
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

        // 4. The card, the rule and the board may have changed while the agent answered.
        guard await stillDue() else { return nil }

        // 5. Publish, but only the commits the agent saw. If another release came out meanwhile, the publisher reads other
        //    commits: nothing is created and the agent is asked about the new ones.
        var decided = false, moved = false
        let line = publish(repo: repo, mergeSha: pr.mergeSha, runner: runner, lockFolder: lockFolder) { now in
            guard now.map(\.sha) == range.map(\.sha) else { moved = true; return .failure(notYet) }
            decided = true
            return .success((decision, releaseFloor(now)))
        }
        if moved { continue }
        if case let .released(_, tag, _) = line { released(pr.mergeSha, tag); return releaseLineText(line) }
        // A stop before the decision created nothing, so the card stays due; one after it is the publisher's answer.
        return decided ? releaseLineText(line) : nil
    }
}

/// The latest release's tag: `.some(nil)` when the repo has none yet, nil when `gh` could not say.
func latestReleaseTag(repo: String, runner: any CommandRunner) -> String?? {
    let latest = runner.run(["gh", "api", "repos/\(repo)/releases/latest"], in: triggerDir)
    if latest.status == 0 {
        struct Latest: Decodable { var tag_name: String }
        guard let tag = (try? JSONDecoder().decode(Latest.self, from: Data(latest.out.utf8)))?.tag_name else { return nil }
        return .some(tag)
    }
    return (latest.err + latest.out).contains("HTTP 404") ? .some(nil) : nil
}

/// How many times a job asks the agent about a range before it gives up on a latest release that keeps moving.
let releaseRangeRounds = 3

private func prViewCommand(_ job: ReleaseJob) -> [String] {
    ["gh", "pr", "view", job.pr.absoluteString, "--json", "state,mergeCommit,mergedAt"]
}

/// The PR's state: `merged` set when it is `MERGED`; nil when the answer cannot be read.
func prState(_ json: String) -> (state: String, merged: (mergeSha: String, mergedAt: Date)?)? {
    struct View: Decodable { var state: String }
    guard let view = try? JSONDecoder().decode(View.self, from: Data(json.utf8)) else { return nil }
    if view.state != "MERGED" { return (view.state, nil) }
    guard let merged = mergedPR(json) else { return nil }
    return (view.state, merged)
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
