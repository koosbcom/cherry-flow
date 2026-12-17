import Foundation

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

/// The `gh` arguments that list the commits of the next release: the compare from the last release to `head`, or, with
/// no release yet, the latest 50 commits of `head`.
public func releaseCommitsCommand(repo: String, base: String?, head: String) -> [String] {
    guard let base else { return ["gh", "api", "repos/\(repo)/commits?sha=\(head)&per_page=50"] }
    return ["gh", "api", "repos/\(repo)/compare/\(base)...\(head)"]
}

/// The commits in a compare answer (`{"commits":[…]}`) or a commits answer (`[…]`); nil when it cannot be read.
public func parseReleaseCommits(_ json: String) -> [ReleaseCommit]? {
    struct Item: Decodable { struct C: Decodable { var message: String }; var sha: String; var commit: C }
    struct Compare: Decodable { var commits: [Item] }
    let data = Data(json.utf8), decoder = JSONDecoder()
    guard let items = (try? decoder.decode(Compare.self, from: data))?.commits ?? (try? decoder.decode([Item].self, from: data)) else { return nil }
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
public func publishRelease(repo: String, mergeSha: String, decision: ReleaseDecision, floor: ReleaseLevel?, runner: any CommandRunner) -> String {
    releaseLineText(publish(repo: repo, mergeSha: mergeSha, runner: runner) { _ in .success((decision, floor)) })
}

private struct PublishStop: Error { var line: ReleaseLine }

/// The publishing steps; `decide` gets the commits of the release and gives the decision and floor, or why not.
private func publish(repo: String, mergeSha: String, runner: any CommandRunner,
                     decide: ([ReleaseCommit]) -> Result<(ReleaseDecision, ReleaseLevel?), PublishStop>) -> ReleaseLine {
    func stop(_ why: String) -> PublishStop { PublishStop(line: .notReleased(repo: repo, why: why)) }
    func gh(_ args: [String]) throws -> String {
        let r = runner.run(args, in: here)
        guard r.status == 0 else { throw stop(firstLine(r.err) ?? firstLine(r.out) ?? "gh exited \(r.status)") }
        return r.out
    }
    do {
        guard repo.wholeMatch(of: /[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+/) != nil else { throw stop("not an owner/repo name") }
        guard mergeSha.wholeMatch(of: /[0-9a-f]{40}/) != nil else { throw stop("\(mergeSha) is not a full merge sha") }

        // 1. A semver tag already on the sha: its release, or a stop. A retry never creates a second release.
        let tags = try gh(["gh", "api", "repos/\(repo)/tags", "--paginate", "--jq", ".[] | .name + \" \" + .commit.sha"])
            .split(whereSeparator: \.isNewline).compactMap { line -> (name: String, sha: String)? in
                let parts = line.split(separator: " ")
                return parts.count == 2 ? (String(parts[0]), String(parts[1]).lowercased()) : nil
            }
        let semver = tags.filter { isReleaseSemver($0.name) }
        if let onSha = semver.first(where: { $0.sha == mergeSha }) {
            let view = runner.run(["gh", "release", "view", onSha.name, "--repo", repo, "--json", "url"], in: here)
            if view.status != 0, view.err.lowercased().contains("not found") {
                throw stop("tag \(onSha.name) already on \(mergeSha) without a release")
            }
            guard view.status == 0 else { throw stop(firstLine(view.err) ?? "gh exited \(view.status)") }
            guard let url = releaseURL(view.out) else { throw stop("the release of \(onSha.name) has no url") }
            return .released(repo: repo, tag: onSha.name, url: url)
        }

        // 2. The latest release, any tag: only the start of the commit range. 404 means none yet.
        var base: String?
        let latest = runner.run(["gh", "api", "repos/\(repo)/releases/latest"], in: here)
        if latest.status == 0 {
            struct Latest: Decodable { var tag_name: String }
            guard let tag = (try? JSONDecoder().decode(Latest.self, from: Data(latest.out.utf8)))?.tag_name else {
                throw stop("the latest release could not be read")
            }
            base = tag
        } else if !latest.err.contains("HTTP 404") {
            throw stop(firstLine(latest.err) ?? "gh exited \(latest.status)")
        }
        guard let range = parseReleaseCommits(try gh(releaseCommitsCommand(repo: repo, base: base, head: mergeSha))) else {
            throw stop("the commits since \(base ?? "the start") could not be read")
        }
        let (decision, floor) = try decide(range).get()

        // 3. The new tag above the highest semver tag, created on the merge sha, not on HEAD.
        let tag = nextReleaseTag(tags: semver.map(\.name), level: finalReleaseLevel(decision: decision, floor: floor))
        let notes = releaseNotes(decision: decision, floor: floor, range: range)
        let created = try gh(["gh", "release", "create", tag, "--repo", repo, "--target", mergeSha,
                              "--generate-notes", "--notes", notes, "--latest", "--fail-on-no-commits"])

        // 4. The url GitHub gives the release; `gh release create` prints it too, for when the view fails.
        let view = runner.run(["gh", "release", "view", tag, "--repo", repo, "--json", "url"], in: here)
        if view.status == 0, let url = releaseURL(view.out) { return .released(repo: repo, tag: tag, url: url) }
        if let url = created.split(whereSeparator: \.isWhitespace).map(String.init).last(where: { $0.hasPrefix("https://") }) {
            return .released(repo: repo, tag: tag, url: url)
        }
        throw stop(firstLine(view.err) ?? "the url of release \(tag) could not be read")
    } catch let s as PublishStop {
        return s.line
    } catch {
        return .notReleased(repo: repo, why: "\(error)")
    }
}

private let here = FileManager.default.temporaryDirectory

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
/// agent's reply in the file, checked by `parseReleaseDecision` against the commits of the release. Prints the line.
/// Exit 0 when released (now or before), 1 when not released, 2 on wrong use (nothing runs).
public func runReleaseCommand(_ args: [String], runner: any CommandRunner, readFile: (String) -> String?) -> (code: Int32, output: String) {
    let usage = "usage: cherry-flow release --repo <owner/repo> --sha <40 hex> --decision-file <json>"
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
          let sha = options["--sha"], sha.wholeMatch(of: /[0-9a-f]{40}/) != nil,
          let file = options["--decision-file"], let reply = readFile(file) else { return (2, usage) }
    let line = publish(repo: repo, mergeSha: sha, runner: runner) { range in
        switch parseReleaseDecision(reply, range: range) {
        case .success(let d): return .success((d, releaseFloor(range)))
        case .failure(let p): return .failure(PublishStop(line: .notReleased(repo: repo, why: "the decision file does not fit the commits: \(p.message)")))
        }
    }
    if case .released = line { return (0, releaseLineText(line)) }
    return (1, releaseLineText(line))
}
