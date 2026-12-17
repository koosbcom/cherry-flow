import Foundation
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

// CF-411: publish at most one release per merge through `gh`, and say so in one line: `Released:` with the link, or
// `Not released:` with the reason. Every line goes to the card or the dispatcher, so it stays English (ReleaseRule.txt).

/// One release line as the card shows it.
public enum ReleaseLine: Equatable, Sendable {
    case released(repo: String, tag: String, url: String)
    case notReleased(repo: String, why: String)
}

/// The line's text: `Released: <owner/repo>@<tag> <url>` or `Not released: <owner/repo>: <why>`, always one line.
public func releaseLineText(_ line: ReleaseLine) -> String {
    switch line {
    case let .released(repo, tag, url): return "Released: \(repo)@\(tag) \(url)"
    case let .notReleased(repo, why): return "Not released: \(repo): \(oneLine(why))"
    }
}

/// The release lines in `text`, in order; other lines are skipped.
public func parseReleaseLines(_ text: String) -> [ReleaseLine] {
    text.split(whereSeparator: \.isNewline).compactMap { raw in
        let line = raw.trimmingCharacters(in: .whitespaces)
        if let m = line.wholeMatch(of: /Released: ([A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+)@(\S+) (\S+)/) {
            return .released(repo: String(m.1), tag: String(m.2), url: String(m.3))
        }
        if let m = line.wholeMatch(of: /Not released: ([A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+): (.+)/) {
            return .notReleased(repo: String(m.1), why: String(m.2))
        }
        return nil
    }
}

// MARK: - Reading GitHub

/// The `gh` arguments that list the commits of the next release: every page of the compare from the last release to
/// `head`, or, with no release yet, the latest 50 commits of `head`. The base is percent-encoded, so a tag with `#`, `?`
/// or `%` stays part of the path.
public func releaseCommitsCommand(repo: String, base: String?, head: String) -> [String] {
    guard let base else { return ["gh", "api", "repos/\(repo)/commits?sha=\(head)&per_page=50"] }
    return ["gh", "api", "repos/\(repo)/compare/\(pathRef(base))...\(pathRef(head))?per_page=100", "--paginate", "--slurp"]
}

/// A ref as one piece of a URL path: everything but letters, digits, `-._~` and `/` is percent-encoded.
private func pathRef(_ ref: String) -> String {
    let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~/")
    return ref.addingPercentEncoding(withAllowedCharacters: allowed) ?? ref
}

/// The commits in a compare answer (`{"commits":[…]}`), a commits answer (`[…]`), or either one's pages slurped into a
/// list by `gh api --paginate --slurp`; nil when it cannot be read.
public func parseReleaseCommits(_ json: String) -> [ReleaseCommit]? {
    struct Item: Decodable { struct C: Decodable { var message: String }; var sha: String; var commit: C }
    struct Compare: Decodable { var commits: [Item] }
    let data = Data(json.utf8), decoder = JSONDecoder()
    guard let items = (try? decoder.decode(Compare.self, from: data))?.commits
            ?? (try? decoder.decode([Item].self, from: data))
            ?? (try? decoder.decode([Compare].self, from: data))?.flatMap(\.commits)
            ?? (try? decoder.decode([[Item]].self, from: data))?.flatMap({ $0 }) else { return nil }
    return items.map { item in
        let message = item.commit.message.replacingOccurrences(of: "\r\n", with: "\n")
        let parts = message.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
        let body = parts.count > 1 ? String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines) : ""
        return ReleaseCommit(sha: item.sha, subject: String(parts[0]), body: body)
    }
}

/// A release tag as the decider counts it (2026-12-17): an optional lowercase `v` and three numbers, nothing else.
func isReleaseSemver(_ tag: String) -> Bool {
    tag.wholeMatch(of: /v?(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)/) != nil
}

// MARK: - Publishing

/// Publishes the release of `mergeSha` with the checked `decision`, and returns its line. In order: the tags (a semver
/// tag already on the sha is reused, never created again), the latest release, the commits since it, `gh release
/// create` on the merge sha, and the release url. Any `gh` error is one `Not released:` line with its first line.
/// Runs for the same repo and sha, in this process or another of this user, take turns on a lock in `lockFolder`, so two
/// never both create.
public func publishRelease(repo: String, mergeSha: String, decision: ReleaseDecision, floor: ReleaseLevel?, runner: any CommandRunner,
                           lockFolder: URL = releaseLockFolder()) -> String {
    releaseLineText(publish(repo: repo, mergeSha: mergeSha, runner: runner, lockFolder: lockFolder) { _ in .success((decision, floor)) })
}

/// Where release locks live: one folder per user, found through the account's home in the user database, so neither
/// `TMPDIR` nor `HOME` splits it.
public func releaseLockFolder() -> URL {
    let home = getpwuid(getuid()).flatMap { $0.pointee.pw_dir.map { String(cString: $0) } } ?? NSHomeDirectory()
    #if os(macOS)
    return URL(fileURLWithPath: home).appendingPathComponent("Library/Application Support/Cherry Flow/release-locks")
    #else
    return URL(fileURLWithPath: home).appendingPathComponent(".cache/cherry-flow/release-locks")
    #endif
}

/// The lock file of one repo and merge: GitHub names are not case-sensitive, so the key is lowercase.
func releaseLockFile(in folder: URL, repo: String, mergeSha: String) -> URL {
    folder.appendingPathComponent("\(repo.lowercased().replacingOccurrences(of: "/", with: "__"))@\(mergeSha.lowercased()).lock")
}

private struct PublishStop: Error { var line: ReleaseLine }

/// The publishing steps; `decide` gets the commits of the release and gives the decision and floor, or why not.
private func publish(repo: String, mergeSha: String, runner: any CommandRunner, lockFolder: URL,
                     decide: ([ReleaseCommit]) -> Result<(ReleaseDecision, ReleaseLevel?), PublishStop>) -> ReleaseLine {
    func stop(_ why: String) -> PublishStop { PublishStop(line: .notReleased(repo: repo, why: why)) }
    func gh(_ args: [String]) throws -> String {
        let r = runner.run(args, in: here)
        guard r.status == 0 else { throw stop(ghError(r)) }
        return r.out
    }
    let mergeSha = mergeSha.lowercased()
    guard repo.wholeMatch(of: /[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+/) != nil else { return .notReleased(repo: repo, why: "not an owner/repo name") }
    guard mergeSha.wholeMatch(of: /[0-9a-f]{40}/) != nil else { return .notReleased(repo: repo, why: "\(mergeSha) is not a full merge sha") }
    // One run at a time per repo and sha: the check for an existing tag and the create happen as one step.
    try? FileManager.default.createDirectory(at: lockFolder, withIntermediateDirectories: true)
    let lock = releaseLockFile(in: lockFolder, repo: repo, mergeSha: mergeSha)
    let fd = open(lock.path, O_CREAT | O_RDWR, 0o600)
    guard fd >= 0 else { return .notReleased(repo: repo, why: "could not lock \(lock.path)") }
    defer { _ = close(fd) } // closing drops the lock
    var locked = flock(fd, LOCK_EX)
    while locked != 0 && errno == EINTR { locked = flock(fd, LOCK_EX) }
    guard locked == 0 else { return .notReleased(repo: repo, why: "could not lock \(lock.path)") }
    do {
        // 1. A semver tag already on the sha: the release of any of them, or a stop. A retry never creates a second release.
        let tags = try gh(["gh", "api", "repos/\(repo)/tags", "--paginate", "--jq", ".[] | .name + \" \" + .commit.sha"])
            .split(whereSeparator: \.isNewline).compactMap { line -> (name: String, sha: String)? in
                let parts = line.split(separator: " ")
                return parts.count == 2 ? (String(parts[0]), String(parts[1]).lowercased()) : nil
            }
        let semver = tags.filter { isReleaseSemver($0.name) }
        let onSha = semver.filter { $0.sha == mergeSha }
        for tag in onSha {
            let view = runner.run(["gh", "release", "view", tag.name, "--repo", repo, "--json", "url"], in: here)
            if view.status != 0, (view.err + view.out).lowercased().contains("release not found") { continue }
            guard view.status == 0 else { throw stop(ghError(view)) }
            guard let url = releaseURL(view.out) else { throw stop("the release of \(tag.name) has no url") }
            return .released(repo: repo, tag: tag.name, url: url)
        }
        if let first = onSha.first { throw stop("tag \(first.name) already on \(mergeSha) without a release") }

        // 2. The latest release, any tag: only the start of the commit range. 404 means none yet.
        var base: String?
        let latest = runner.run(["gh", "api", "repos/\(repo)/releases/latest"], in: here)
        if latest.status == 0 {
            struct Latest: Decodable { var tag_name: String }
            guard let tag = (try? JSONDecoder().decode(Latest.self, from: Data(latest.out.utf8)))?.tag_name else {
                throw stop("the latest release could not be read")
            }
            base = tag
        } else if !(latest.err + latest.out).contains("HTTP 404") {
            throw stop(ghError(latest))
        }
        guard let range = parseReleaseCommits(try gh(releaseCommitsCommand(repo: repo, base: base, head: mergeSha))) else {
            throw stop("the commits since \(base ?? "the start") could not be read")
        }
        let (decision, floor) = try decide(range).get()

        // 3. The new tag above the highest semver tag, created on the merge sha, not on HEAD.
        let tag = nextReleaseTag(tags: semver.map(\.name), level: finalReleaseLevel(decision: decision, floor: floor))
        let notes = releaseNotes(decision: decision, floor: floor, range: range)
        _ = try gh(["gh", "release", "create", tag, "--repo", repo, "--target", mergeSha,
                    "--generate-notes", "--notes", notes, "--latest", "--fail-on-no-commits"])

        // 4. The url GitHub gives the release. If it cannot be read the line says so; a retry finds the release.
        guard let url = releaseURL(try gh(["gh", "release", "view", tag, "--repo", repo, "--json", "url"])) else {
            throw stop("the url of release \(tag) could not be read")
        }
        return .released(repo: repo, tag: tag, url: url)
    } catch let s as PublishStop {
        return s.line
    } catch {
        return .notReleased(repo: repo, why: "\(error)")
    }
}

private let here = FileManager.default.temporaryDirectory

/// The first line `gh` printed about its failure, on stderr or, failing that, stdout.
private func ghError(_ r: CommandResult) -> String {
    firstLine(r.err) ?? firstLine(r.out) ?? "gh exited \(r.status)"
}

private func releaseURL(_ json: String) -> String? {
    struct View: Decodable { var url: String }
    guard let url = (try? JSONDecoder().decode(View.self, from: Data(json.utf8)))?.url, url.hasPrefix("https://"),
          !url.contains(where: \.isWhitespace) else { return nil }
    return url
}

private func firstLine(_ text: String) -> String? {
    text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty }
}

private func oneLine(_ text: String) -> String {
    text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: " ")
}

// MARK: - CLI

/// `cherry-flow release --repo <owner/repo> --sha <40 hex> --decision-file <json>`: publishes the merge's release with the
/// agent's reply in the file. Before any `gh` call the file must hold a well-formed decision (`parseReleaseDecision`);
/// the commits it cites are checked once the release's commits are read. Prints the line.
/// Exit 0 when released (now or before), 1 when not released, 2 on wrong use (nothing runs).
public func runReleaseCommand(_ args: [String], runner: any CommandRunner, readFile: (String) -> String?,
                              lockFolder: URL = releaseLockFolder()) -> (code: Int32, output: String) {
    let usage = releaseUsage
    guard args.first == "release" else { return (2, usage) }
    var options: [String: String] = [:]
    var i = 1
    while i < args.count {
        let key = args[i]
        guard ["--repo", "--sha", "--decision-file"].contains(key), options[key] == nil, i + 1 < args.count, !args[i + 1].hasPrefix("--") else { return (2, usage) }
        options[key] = args[i + 1]
        i += 2
    }
    guard let repo = options["--repo"], repo.wholeMatch(of: /[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+/) != nil,
          let sha = options["--sha"]?.lowercased(), sha.wholeMatch(of: /[0-9a-f]{40}/) != nil,
          let file = options["--decision-file"], let reply = readFile(file) else { return (2, usage) }
    // With no commits to match, a well-formed decision fails only on its first cited commit; anything else is wrong use.
    if let problem = releaseDecisionShapeProblem(reply) { return (2, usage + "\n" + "decision file: \(problem)") }
    let line = publish(repo: repo, mergeSha: sha, runner: runner, lockFolder: lockFolder) { range in
        switch parseReleaseDecision(reply, range: range) {
        case .success(let d): return .success((d, releaseFloor(range)))
        case .failure(let p): return .failure(PublishStop(line: .notReleased(repo: repo, why: "the decision file does not fit the commits: \(p.message)")))
        }
    }
    if case .released = line { return (0, releaseLineText(line)) }
    return (1, releaseLineText(line))
}

/// The usage line of `cherry-flow release`.
public let releaseUsage = "usage: cherry-flow release --repo <owner/repo> --sha <40 hex> --decision-file <json>"

/// Why the reply is not a well-formed decision, before the commits are known; nil when it is. `parseReleaseDecision`
/// reads it against stand-in commits, one per cited short sha, so only membership in the real range is left for later;
/// each cited sha must be 4 to 40 hex digits.
func releaseDecisionShapeProblem(_ reply: String) -> String? {
    var standIns: [ReleaseCommit] = []
    for _ in 0...200 {
        switch parseReleaseDecision(reply, range: standIns) {
        case .success: return nil
        case .failure(let p):
            guard isCitationProblem(p) else { return p.message }
            let cited = String(p.message.dropFirst("Commit ".count).prefix { $0 != " " })
            guard cited.wholeMatch(of: /[0-9a-f]{4,40}/) != nil else { return "\(cited) is not a short commit sha" }
            // Already stood in for: two citations share a prefix, which only the real range can settle.
            if standIns.contains(where: { $0.sha.hasPrefix(cited) }) { return nil }
            standIns.append(ReleaseCommit(sha: cited + String(repeating: "0", count: 40 - cited.count), subject: "", body: ""))
        }
    }
    return "too many commits cited"
}

/// The refusal `parseReleaseDecision` gives for a cited commit not in the range, the only one that depends on the range.
private func isCitationProblem(_ p: ReplyProblem) -> Bool {
    p.message.hasPrefix("Commit ") && p.message.hasSuffix("is not one of the commits listed. Cite only the short shas shown in the list.")
}
