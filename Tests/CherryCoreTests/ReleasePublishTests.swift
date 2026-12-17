import Foundation
import Testing
@testable import CherryCore

// CF-411: one release per merge through `gh`, the Released / Not released lines and `cherry-flow release`. No network:
// every `gh` call goes to a fake that answers from a script.

private let repo = "acme/garden-app"
private let merge = "0123456789abcdef0123456789abcdef01234567"
private let older = "fedcba9876543210fedcba9876543210fedcba98"
private let feat = ReleaseCommit(sha: "b2c3d4e5f60718293a4b5c6d7e8f901234567890", subject: "feat: sounds for alerts", body: "Adds one sound per event.")
private let fix = ReleaseCommit(sha: "a1b2c3d4e5f60718293a4b5c6d7e8f9012345678", subject: "fix: the sidebar keeps its width", body: "")
private let decision = ReleaseDecision(level: .minor, why: "Adds alert sounds.", commits: [feat])

private func ok(_ out: String = "") -> CommandResult { CommandResult(status: 0, out: out, err: "") }
private func fail(_ err: String) -> CommandResult { CommandResult(status: 1, out: "", err: err) }

/// The compare answer GitHub gives for `fix` then `feat`.
private let compareJSON = """
{"commits":[{"sha":"\(fix.sha)","commit":{"message":"\(fix.subject)"}},{"sha":"\(feat.sha)","commit":{"message":"\(feat.subject)\\n\\n\(feat.body)"}}]}
"""

/// Answers `gh` like GitHub would for a repo whose tags, latest release and releases are given. Safe to call from
/// several threads; `tagsDelay` holds the tag listing so two runs can overlap.
private final class FakeRunner: CommandRunner, @unchecked Sendable {
    var commands: [[String]] = []
    var tags: [(name: String, sha: String)] = [("v1.4.2", older), ("nightly", older)]
    var latest: String? = "v1.4.2"
    var releases: Set<String> = ["v1.4.2"]
    var create: CommandResult?
    var view: CommandResult?
    /// The compare answer, as `gh api --paginate --slurp` gives it: one entry per page.
    var comparePages: [String] = [compareJSON]
    var tagsDelay: TimeInterval = 0
    private let lock = NSLock()
    func run(_ args: [String], in dir: URL) -> CommandResult {
        if args.starts(with: ["gh", "api", "repos/\(repo)/tags"]), tagsDelay > 0 {
            let listed = lock.withLock { tags.map { "\($0.name) \($0.sha)\n" }.joined() }
            Thread.sleep(forTimeInterval: tagsDelay)
            lock.withLock { commands.append(args) }
            return ok(listed)
        }
        return lock.withLock { answer(args) }
    }
    private func answer(_ args: [String]) -> CommandResult {
        commands.append(args)
        guard args.first == "gh" else { return fail("not gh") }
        if args.starts(with: ["gh", "api", "repos/\(repo)/tags"]) {
            return ok(tags.map { "\($0.name) \($0.sha)\n" }.joined())
        }
        if args.starts(with: ["gh", "api", "repos/\(repo)/releases/latest"]) {
            guard let latest else { return fail("gh: Not Found (HTTP 404)") }
            return ok(#"{"tag_name":"\#(latest)","html_url":"https://github.com/\#(repo)/releases/tag/\#(latest)"}"#)
        }
        if args.count > 2, args[0...1] == ["gh", "api"], args[2].hasPrefix("repos/\(repo)/compare/") || args[2].hasPrefix("repos/\(repo)/commits?") {
            return ok(args.contains("--slurp") ? "[" + comparePages.joined(separator: ",") + "]" : compareJSON)
        }
        if args.starts(with: ["gh", "release", "create"]) {
            if let create { return create }
            releases.insert(args[3]); tags.append((args[3], merge))
            return ok("https://github.com/\(repo)/releases/tag/\(args[3])\n")
        }
        if args.starts(with: ["gh", "release", "view"]) {
            if let view, args[3] != "v1.4.2" { return view }
            guard releases.contains(args[3]) else { return fail("release not found") }
            return ok(#"{"url":"https://github.com/\#(repo)/releases/tag/\#(args[3])"}"#)
        }
        return fail("unexpected: \(args.joined(separator: " "))")
    }
    var creates: [[String]] { lock.withLock { commands.filter { $0.starts(with: ["gh", "release", "create"]) } } }
}

/// Locks for the tests, never the user's own folder.
private let testLocks = FileManager.default.temporaryDirectory.appendingPathComponent("cherry-flow-release-locks-tests")

private final class LinesBox: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    func add(_ line: String) { lock.withLock { lines.append(line) } }
    var all: [String] { lock.withLock { lines } }
}

@Suite struct ReleasePublishTests {
    @Test("S3 publishes on the merge sha and returns a Released line with the url") func publishes() throws {
        let fake = FakeRunner()
        let line = publishRelease(repo: repo, mergeSha: merge, decision: decision, floor: nil, runner: fake, lockFolder: testLocks)
        #expect(line == "Released: \(repo)@v1.5.0 https://github.com/\(repo)/releases/tag/v1.5.0")
        let create = try #require(fake.creates.first)
        #expect(fake.creates.count == 1)
        #expect(create[3] == "v1.5.0")
        func value(_ flag: String) -> String? { create.firstIndex(of: flag).flatMap { $0 + 1 < create.count ? create[$0 + 1] : nil } }
        #expect(value("--target") == merge)
        #expect(value("--repo") == repo)
        #expect(create.contains("--latest") && create.contains("--generate-notes") && create.contains("--fail-on-no-commits"))
        #expect(value("--notes") == releaseNotes(decision: decision, floor: nil, range: [fix, feat]))
        // The order the card sets: tags, latest release, the commits, create, then the url.
        let order = fake.commands.map { $0.prefix(3).joined(separator: " ") }
        #expect(order == ["gh api repos/\(repo)/tags", "gh api repos/\(repo)/releases/latest",
                          "gh api repos/\(repo)/compare/v1.4.2...\(merge)?per_page=100", "gh release create", "gh release view"])
    }

    @Test("a breaking floor raises the tag; no release yet reads the commits of the sha") func floorAndFirst() throws {
        let fake = FakeRunner()
        fake.tags = []; fake.latest = nil; fake.releases = []
        let line = publishRelease(repo: repo, mergeSha: merge, decision: decision, floor: .major, runner: fake, lockFolder: testLocks)
        #expect(line == "Released: \(repo)@v1.0.0 https://github.com/\(repo)/releases/tag/v1.0.0")
        #expect(fake.commands.contains(["gh", "api", "repos/\(repo)/commits?sha=\(merge)&per_page=50"]))
    }

    @Test("only full semver tags count; the highest is compared as numbers and keeps its style") func semverOnly() throws {
        let fake = FakeRunner()
        fake.tags = [("1.9.0", older), ("1.10.0", older), ("v2.0.0-rc.1", older), ("V3.0.0", older), ("nightly", merge)]
        fake.latest = "nightly"
        let line = publishRelease(repo: repo, mergeSha: merge, decision: decision, floor: nil, runner: fake, lockFolder: testLocks)
        #expect(line == "Released: \(repo)@1.11.0 https://github.com/\(repo)/releases/tag/1.11.0")
        // A non-semver latest release is still the base of the commit range.
        #expect(fake.commands.contains(["gh", "api", "repos/\(repo)/compare/nightly...\(merge)?per_page=100", "--paginate", "--slurp"]))
        #expect(releaseCommitsCommand(repo: repo, base: nil, head: merge) == ["gh", "api", "repos/\(repo)/commits?sha=\(merge)&per_page=50"])
    }

    @Test("S3 retry on a sha that already has a release reuses it") func retry() {
        let fake = FakeRunner()
        let first = publishRelease(repo: repo, mergeSha: merge, decision: decision, floor: nil, runner: fake, lockFolder: testLocks)
        let again = publishRelease(repo: repo, mergeSha: merge, decision: decision, floor: nil, runner: fake, lockFolder: testLocks)
        #expect(again == first)
        #expect(fake.creates.count == 1)

        let other = FakeRunner()
        other.tags = [("v2.0.0", merge)]; other.releases = ["v2.0.0"]
        #expect(publishRelease(repo: repo, mergeSha: merge, decision: decision, floor: nil, runner: other, lockFolder: testLocks)
            == "Released: \(repo)@v2.0.0 https://github.com/\(repo)/releases/tag/v2.0.0")
        #expect(other.creates.isEmpty)
    }

    @Test("tag on the sha without a release gives Not released") func tagWithoutRelease() {
        let fake = FakeRunner()
        fake.tags = [("v2.0.0", merge)]; fake.releases = []
        #expect(publishRelease(repo: repo, mergeSha: merge, decision: decision, floor: nil, runner: fake, lockFolder: testLocks)
            == "Not released: \(repo): tag v2.0.0 already on \(merge) without a release")
        #expect(fake.creates.isEmpty)
    }

    @Test("S4 tag creation refused turns into one Not released line") func refused() {
        let fake = FakeRunner()
        fake.create = fail("HTTP 422: Repository rule violations found\n\nCannot create ref due to creations being restricted.\n")
        let line = publishRelease(repo: repo, mergeSha: merge, decision: decision, floor: nil, runner: fake, lockFolder: testLocks)
        #expect(line == "Not released: \(repo): HTTP 422: Repository rule violations found")
        #expect(fake.creates.count == 1)
        #expect(!fake.commands.contains { $0.starts(with: ["gh", "release", "view"]) })
        #expect(parseReleaseLines(line) == [.notReleased(repo: repo, why: "HTTP 422: Repository rule violations found")])
    }

    @Test("any gh error on the way is one Not released line with its first line") func ghErrors() {
        final class Down: CommandRunner, @unchecked Sendable {
            func run(_ args: [String], in dir: URL) -> CommandResult { CommandResult(status: 1, out: "", err: "\nerror connecting to api.github.com\nmore") }
        }
        #expect(publishRelease(repo: repo, mergeSha: merge, decision: decision, floor: nil, runner: Down(), lockFolder: testLocks)
            == "Not released: \(repo): error connecting to api.github.com")
    }

    @Test("Released and Not released lines parse back") func linesParse() {
        let text = """
        Released: acme/garden-app@v1.5.0 https://github.com/acme/garden-app/releases/tag/v1.5.0
        something else
        Not released: acme/garden-app: tag v2.0.0 already on \(merge) without a release
        """
        #expect(parseReleaseLines(text) == [
            .released(repo: "acme/garden-app", tag: "v1.5.0", url: "https://github.com/acme/garden-app/releases/tag/v1.5.0"),
            .notReleased(repo: "acme/garden-app", why: "tag v2.0.0 already on \(merge) without a release"),
        ])
        #expect(releaseLineText(.released(repo: repo, tag: "v1.5.0", url: "https://x.test/r")) == "Released: \(repo)@v1.5.0 https://x.test/r")
        #expect(releaseLineText(.notReleased(repo: repo, why: "no")) == "Not released: \(repo): no")
    }

    @Test("parseReleaseCommits reads compare and commits answers") func commitsParse() {
        #expect(parseReleaseCommits(compareJSON) == [fix, feat])
        let list = #"[{"sha":"\#(feat.sha)","commit":{"message":"feat: sounds for alerts\n\nAdds one sound per event."}}]"#
        #expect(parseReleaseCommits(list) == [feat])
        #expect(parseReleaseCommits("not json") == nil)
    }

    @Test("cli wrong use exits 2 and runs nothing") func cliWrongUse() {
        let fake = FakeRunner()
        let file: (String) -> String? = {
            switch $0 {
            case "/d.json": return #"{"level":"minor","why":"Adds alert sounds.","commits":["b2c3d4e"]}"#
            case "/notjson.json": return "not json"
            case "/nocommit.json": return #"{"level":"minor","why":"Adds alert sounds.","commits":[]}"#
            default: return nil
            }
        }
        let wrong: [[String]] = [
            ["release"],
            ["release", "--repo", repo, "--sha", merge],
            ["release", "--repo", "garden", "--sha", merge, "--decision-file", "/d.json"],
            ["release", "--repo", repo, "--sha", "abc123", "--decision-file", "/d.json"],
            ["release", "--repo", repo, "--sha", merge, "--decision-file", "/notjson.json"],
            ["release", "--repo", repo, "--sha", merge, "--decision-file", "/nocommit.json"],
            ["release", "--repo", repo, "--sha", merge, "--decision-file", "/missing.json"],
            ["release", "--repo", repo, "--sha", merge, "--decision-file", "/d.json", "--extra", "x"],
            ["release", "--repo", repo, "--repo", repo, "--sha", merge, "--decision-file", "/d.json"],
        ]
        for args in wrong {
            let r = runReleaseCommand(args, runner: fake, readFile: file, lockFolder: testLocks)
            #expect(r.code == 2, "\(args)")
            #expect(r.output.hasPrefix("usage: cherry-flow release"), "\(args)")
        }
        #expect(fake.commands.isEmpty)

        // F6: a release already on the sha does not let a malformed file through.
        let released = FakeRunner()
        released.tags = [("v2.0.0", merge)]; released.releases = ["v2.0.0"]
        let r = runReleaseCommand(["release", "--repo", repo, "--sha", merge, "--decision-file", "/notjson.json"], runner: released, readFile: file, lockFolder: testLocks)
        #expect(r.code == 2)
        #expect(released.commands.isEmpty)
    }

    @Test("F9 every cited commit must look like a short sha before gh runs") func citedShape() {
        let released = FakeRunner()
        released.tags = [("v2.0.0", merge)]; released.releases = ["v2.0.0"]
        let args = ["release", "--repo", repo, "--sha", merge, "--decision-file", "/d.json"]
        for cited in [#"["banana"]"#, #"["b2c3d4e","banana"]"#, #"["abc"]"#, #"[" "]"#] {
            let file: (String) -> String? = { _ in #"{"level":"minor","why":"Adds alert sounds.","commits":\#(cited)}"# }
            let r = runReleaseCommand(args, runner: released, readFile: file, lockFolder: testLocks)
            #expect(r.code == 2, "\(cited)")
            #expect(r.output.hasPrefix(releaseUsage + "\ndecision file: "), "\(cited)")
        }
        #expect(released.commands.isEmpty)
        // Well formed, even when two citations share a prefix: only the real range decides.
        #expect(releaseDecisionShapeProblem(#"{"level":"minor","why":"Adds alert sounds.","commits":["b2c3d4e","B2C3"]}"#) == nil)
        #expect(releaseDecisionShapeProblem(#"{"level":"minor","why":"Adds alert sounds.","commits":["b2c3d4e","a1b2c3d"]}"#) == nil)
    }

    @Test("F9 F10 a malformed citation exits 2 before gh even when the sha has a release") func malformedCitations() {
        let args = ["release", "--repo", repo, "--sha", merge, "--decision-file", "/d.json"]
        for cited in [#"["b2c3 banana"]"#, #"["b2c3d4e","b2c3ffff","b2c3","banana"]"#, #"["banana"]"#] {
            let released = FakeRunner()
            released.tags = [("v2.0.0", merge)]; released.releases = ["v2.0.0"]
            let file: (String) -> String? = { _ in #"{"level":"minor","why":"Adds alert sounds.","commits":\#(cited)}"# }
            let r = runReleaseCommand(args, runner: released, readFile: file, lockFolder: testLocks)
            #expect(r.code == 2, "\(cited)")
            #expect(released.commands.isEmpty, "\(cited)")
        }
    }

    @Test("F10 201 valid citations, all in the range, are accepted") func manyCitations() {
        let commits = (1...201).map { ReleaseCommit(sha: String(format: "%08x", $0) + String(repeating: "0", count: 32), subject: "fix: \($0)", body: "") }
        let page = "{\"commits\":[" + commits.map { #"{"sha":"\#($0.sha)","commit":{"message":"\#($0.subject)"}}"# }.joined(separator: ",") + "]}"
        let cited = commits.map { "\"\($0.sha.prefix(8))\"" }.joined(separator: ",")
        let fake = FakeRunner()
        fake.comparePages = [page]
        let file: (String) -> String? = { _ in #"{"level":"patch","why":"Many fixes.","commits":[\#(cited)]}"# }
        let r = runReleaseCommand(["release", "--repo", repo, "--sha", merge, "--decision-file", "/d.json"], runner: fake, readFile: file, lockFolder: testLocks)
        #expect(r.code != 2)
        #expect(r == (0, "Released: \(repo)@v1.4.3 https://github.com/\(repo)/releases/tag/v1.4.3"))
        #expect(fake.creates.count == 1)
    }

    @Test("F1 the lock is per user, with the repo name in lowercase") func lockKey() {
        let folder = URL(fileURLWithPath: "/locks")
        #expect(releaseLockFile(in: folder, repo: "Acme/Garden-App", mergeSha: merge.uppercased())
            == releaseLockFile(in: folder, repo: "acme/garden-app", mergeSha: merge))
        #expect(!releaseLockFolder().path.hasPrefix(FileManager.default.temporaryDirectory.path))
    }

    @Test("F7 an uppercase sha is the same merge") func uppercaseSha() {
        let fake = FakeRunner()
        fake.tags = [("v2.0.0", merge)]; fake.releases = ["v2.0.0"]
        let good: (String) -> String? = { _ in #"{"level":"minor","why":"Adds alert sounds.","commits":["b2c3d4e"]}"# }
        let r = runReleaseCommand(["release", "--repo", repo, "--sha", merge.uppercased(), "--decision-file", "/d.json"], runner: fake, readFile: good, lockFolder: testLocks)
        #expect(r == (0, "Released: \(repo)@v2.0.0 https://github.com/\(repo)/releases/tag/v2.0.0"))
        #expect(publishRelease(repo: repo, mergeSha: merge.uppercased(), decision: decision, floor: nil, runner: fake, lockFolder: testLocks) == r.output)
    }

    @Test("F1 two overlapping runs on one sha create one release") func overlapping() {
        let fake = FakeRunner()
        fake.tagsDelay = 0.2
        let patch = ReleaseDecision(level: .patch, why: "Fixes the sidebar.", commits: [fix])
        let lines = LinesBox()
        DispatchQueue.concurrentPerform(iterations: 2) { i in
            lines.add(publishRelease(repo: repo, mergeSha: merge, decision: i == 0 ? decision : patch, floor: nil, runner: fake, lockFolder: testLocks))
        }
        #expect(fake.creates.count == 1)
        #expect(Set(lines.all).count == 1)
        #expect(lines.all.allSatisfy { $0.hasPrefix("Released: \(repo)@v1.") })
    }

    @Test("F2 two semver tags on the sha: the one with a release is reused") func twoTagsOnSha() {
        let fake = FakeRunner()
        fake.tags = [("v2.0.0", merge), ("v2.0.1", merge)]; fake.releases = ["v2.0.1"]
        #expect(publishRelease(repo: repo, mergeSha: merge, decision: decision, floor: nil, runner: fake, lockFolder: testLocks)
            == "Released: \(repo)@v2.0.1 https://github.com/\(repo)/releases/tag/v2.0.1")
        #expect(fake.creates.isEmpty)
    }

    @Test("F3 a latest tag with reserved characters stays in the compare path") func encodedBase() {
        let fake = FakeRunner()
        fake.latest = "nightly#1"
        _ = publishRelease(repo: repo, mergeSha: merge, decision: decision, floor: nil, runner: fake, lockFolder: testLocks)
        #expect(fake.commands.contains(["gh", "api", "repos/\(repo)/compare/nightly%231...\(merge)?per_page=100", "--paginate", "--slurp"]))
        #expect(releaseCommitsCommand(repo: repo, base: "a?b%c d", head: merge)[2] == "repos/\(repo)/compare/a%3Fb%25c%20d...\(merge)?per_page=100")
    }

    @Test("F4 a breaking commit on a later compare page raises the floor and can be cited") func laterPage() {
        let breaking = ReleaseCommit(sha: "c3d4e5f60718293a4b5c6d7e8f9012345678901a", subject: "fix: card ids from the file name", body: "BREAKING CHANGE: rename old card files.")
        let fake = FakeRunner()
        fake.comparePages = [compareJSON, #"{"commits":[{"sha":"\#(breaking.sha)","commit":{"message":"\#(breaking.subject)\n\n\#(breaking.body)"}}]}"#]
        let reply: (String) -> String? = { _ in #"{"level":"patch","why":"Fixes card ids.","commits":["c3d4e5f"]}"# }
        let r = runReleaseCommand(["release", "--repo", repo, "--sha", merge, "--decision-file", "/d.json"], runner: fake, readFile: reply, lockFolder: testLocks)
        #expect(r == (0, "Released: \(repo)@v2.0.0 https://github.com/\(repo)/releases/tag/v2.0.0"))
    }

    @Test("F5 a failed view after the create is Not released with its first line") func viewFails() {
        let fake = FakeRunner()
        fake.view = CommandResult(status: 1, out: "network timeout\nretry later", err: "")
        #expect(publishRelease(repo: repo, mergeSha: merge, decision: decision, floor: nil, runner: fake, lockFolder: testLocks) == "Not released: \(repo): network timeout")
        let latest = FakeRunner()
        latest.latest = nil
        final class OutOnly: CommandRunner, @unchecked Sendable {
            let inner: FakeRunner
            init(_ inner: FakeRunner) { self.inner = inner }
            func run(_ args: [String], in dir: URL) -> CommandResult {
                if args.starts(with: ["gh", "api", "repos/\(repo)/releases/latest"]) { return CommandResult(status: 1, out: "HTTP 502: Bad Gateway", err: "") }
                return inner.run(args, in: dir)
            }
        }
        #expect(publishRelease(repo: repo, mergeSha: merge, decision: decision, floor: nil, runner: OutOnly(latest), lockFolder: testLocks) == "Not released: \(repo): HTTP 502: Bad Gateway")
    }

    @Test("cli publishes with the decision file, exits 0, and 1 when nothing is released") func cliRuns() {
        let fake = FakeRunner()
        let good: (String) -> String? = { _ in #"{"level":"minor","why":"Adds alert sounds.","commits":["b2c3d4e"]}"# }
        let args = ["release", "--repo", repo, "--sha", merge, "--decision-file", "/d.json"]
        let r = runReleaseCommand(args, runner: fake, readFile: good, lockFolder: testLocks)
        #expect(r.code == 0)
        #expect(r.output == "Released: \(repo)@v1.5.0 https://github.com/\(repo)/releases/tag/v1.5.0")
        // Run again: the release on the sha is reused, still 0.
        #expect(runReleaseCommand(args, runner: fake, readFile: good, lockFolder: testLocks) == (0, r.output))
        #expect(fake.creates.count == 1)

        let refused = FakeRunner()
        refused.create = fail("HTTP 422: Repository rule violations found")
        #expect(runReleaseCommand(args, runner: refused, readFile: good, lockFolder: testLocks) == (1, "Not released: \(repo): HTTP 422: Repository rule violations found"))

        // A decision that cites a commit outside the range is not published.
        let bad = FakeRunner()
        let stray: (String) -> String? = { _ in #"{"level":"minor","why":"Adds alert sounds.","commits":["9999999"]}"# }
        let out = runReleaseCommand(args, runner: bad, readFile: stray, lockFolder: testLocks)
        #expect(out.code == 1)
        #expect(out.output.hasPrefix("Not released: \(repo): the decision file does not fit the commits: "))
        #expect(bad.creates.isEmpty)
    }

    @Test("every English sentence in ReleasePublish.swift is in ReleaseRule.txt with a reason") func machineRead() throws {
        let bare = untranslatedSentences(in: try sourceLines("Sources/CherryCore/ReleasePublish.swift"), allow: "ReleaseRule")
        #expect(bare == [], "\(bare)")
    }
}
