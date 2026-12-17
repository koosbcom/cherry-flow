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

/// Answers `gh` like GitHub would for a repo whose tags, latest release and releases are given.
private final class FakeRunner: CommandRunner, @unchecked Sendable {
    var commands: [[String]] = []
    var tags: [(name: String, sha: String)] = [("v1.4.2", older), ("nightly", older)]
    var latest: String? = "v1.4.2"
    var releases: Set<String> = ["v1.4.2"]
    var create: CommandResult?
    func run(_ args: [String], in dir: URL) -> CommandResult {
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
            return ok(compareJSON)
        }
        if args.starts(with: ["gh", "release", "create"]) {
            if let create { return create }
            releases.insert(args[3]); tags.append((args[3], merge))
            return ok("https://github.com/\(repo)/releases/tag/\(args[3])\n")
        }
        if args.starts(with: ["gh", "release", "view"]) {
            guard releases.contains(args[3]) else { return fail("release not found") }
            return ok(#"{"url":"https://github.com/\#(repo)/releases/tag/\#(args[3])"}"#)
        }
        return fail("unexpected: \(args.joined(separator: " "))")
    }
    var creates: [[String]] { commands.filter { $0.starts(with: ["gh", "release", "create"]) } }
}

@Suite struct ReleasePublishTests {
    @Test("S3 publishes on the merge sha and returns a Released line with the url") func publishes() throws {
        let fake = FakeRunner()
        let line = publishRelease(repo: repo, mergeSha: merge, decision: decision, floor: nil, runner: fake)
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
                          "gh api repos/\(repo)/compare/v1.4.2...\(merge)", "gh release create", "gh release view"])
    }

    @Test("a breaking floor raises the tag; no release yet reads the commits of the sha") func floorAndFirst() throws {
        let fake = FakeRunner()
        fake.tags = []; fake.latest = nil; fake.releases = []
        let line = publishRelease(repo: repo, mergeSha: merge, decision: decision, floor: .major, runner: fake)
        #expect(line == "Released: \(repo)@v1.0.0 https://github.com/\(repo)/releases/tag/v1.0.0")
        #expect(fake.commands.contains(["gh", "api", "repos/\(repo)/commits?sha=\(merge)&per_page=50"]))
    }

    @Test("only full semver tags count; the highest is compared as numbers and keeps its style") func semverOnly() throws {
        let fake = FakeRunner()
        fake.tags = [("1.9.0", older), ("1.10.0", older), ("v2.0.0-rc.1", older), ("V3.0.0", older), ("nightly", merge)]
        fake.latest = "nightly"
        let line = publishRelease(repo: repo, mergeSha: merge, decision: decision, floor: nil, runner: fake)
        #expect(line == "Released: \(repo)@1.11.0 https://github.com/\(repo)/releases/tag/1.11.0")
        // A non-semver latest release is still the base of the commit range.
        #expect(fake.commands.contains(["gh", "api", "repos/\(repo)/compare/nightly...\(merge)"]))
        #expect(releaseCommitsCommand(repo: repo, base: nil, head: merge) == ["gh", "api", "repos/\(repo)/commits?sha=\(merge)&per_page=50"])
    }

    @Test("S3 retry on a sha that already has a release reuses it") func retry() {
        let fake = FakeRunner()
        let first = publishRelease(repo: repo, mergeSha: merge, decision: decision, floor: nil, runner: fake)
        let again = publishRelease(repo: repo, mergeSha: merge, decision: decision, floor: nil, runner: fake)
        #expect(again == first)
        #expect(fake.creates.count == 1)

        let other = FakeRunner()
        other.tags = [("v2.0.0", merge)]; other.releases = ["v2.0.0"]
        #expect(publishRelease(repo: repo, mergeSha: merge, decision: decision, floor: nil, runner: other)
            == "Released: \(repo)@v2.0.0 https://github.com/\(repo)/releases/tag/v2.0.0")
        #expect(other.creates.isEmpty)
    }

    @Test("tag on the sha without a release gives Not released") func tagWithoutRelease() {
        let fake = FakeRunner()
        fake.tags = [("v2.0.0", merge)]; fake.releases = []
        #expect(publishRelease(repo: repo, mergeSha: merge, decision: decision, floor: nil, runner: fake)
            == "Not released: \(repo): tag v2.0.0 already on \(merge) without a release")
        #expect(fake.creates.isEmpty)
    }

    @Test("S4 tag creation refused turns into one Not released line") func refused() {
        let fake = FakeRunner()
        fake.create = fail("HTTP 422: Repository rule violations found\n\nCannot create ref due to creations being restricted.\n")
        let line = publishRelease(repo: repo, mergeSha: merge, decision: decision, floor: nil, runner: fake)
        #expect(line == "Not released: \(repo): HTTP 422: Repository rule violations found")
        #expect(fake.creates.count == 1)
        #expect(!fake.commands.contains { $0.starts(with: ["gh", "release", "view"]) })
        #expect(parseReleaseLines(line) == [.notReleased(repo: repo, why: "HTTP 422: Repository rule violations found")])
    }

    @Test("any gh error on the way is one Not released line with its first line") func ghErrors() {
        final class Down: CommandRunner, @unchecked Sendable {
            func run(_ args: [String], in dir: URL) -> CommandResult { CommandResult(status: 1, out: "", err: "\nerror connecting to api.github.com\nmore") }
        }
        #expect(publishRelease(repo: repo, mergeSha: merge, decision: decision, floor: nil, runner: Down())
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
        let file: (String) -> String? = { $0 == "/d.json" ? #"{"level":"minor","why":"Adds alert sounds.","commits":["b2c3d4e"]}"# : nil }
        let wrong: [[String]] = [
            ["release"],
            ["release", "--repo", repo, "--sha", merge],
            ["release", "--repo", "garden", "--sha", merge, "--decision-file", "/d.json"],
            ["release", "--repo", repo, "--sha", "abc123", "--decision-file", "/d.json"],
            ["release", "--repo", repo, "--sha", merge.uppercased(), "--decision-file", "/d.json"],
            ["release", "--repo", repo, "--sha", merge, "--decision-file", "/missing.json"],
            ["release", "--repo", repo, "--sha", merge, "--decision-file", "/d.json", "--extra", "x"],
            ["release", "--repo", repo, "--repo", repo, "--sha", merge, "--decision-file", "/d.json"],
        ]
        for args in wrong {
            let r = runReleaseCommand(args, runner: fake, readFile: file)
            #expect(r.code == 2, "\(args)")
            #expect(r.output.hasPrefix("usage: cherry-flow release"), "\(args)")
        }
        #expect(fake.commands.isEmpty)
    }

    @Test("cli publishes with the decision file, exits 0, and 1 when nothing is released") func cliRuns() {
        let fake = FakeRunner()
        let good: (String) -> String? = { _ in #"{"level":"minor","why":"Adds alert sounds.","commits":["b2c3d4e"]}"# }
        let args = ["release", "--repo", repo, "--sha", merge, "--decision-file", "/d.json"]
        let r = runReleaseCommand(args, runner: fake, readFile: good)
        #expect(r.code == 0)
        #expect(r.output == "Released: \(repo)@v1.5.0 https://github.com/\(repo)/releases/tag/v1.5.0")
        // Run again: the release on the sha is reused, still 0.
        #expect(runReleaseCommand(args, runner: fake, readFile: good) == (0, r.output))
        #expect(fake.creates.count == 1)

        let refused = FakeRunner()
        refused.create = fail("HTTP 422: Repository rule violations found")
        #expect(runReleaseCommand(args, runner: refused, readFile: good) == (1, "Not released: \(repo): HTTP 422: Repository rule violations found"))

        // A decision that cites a commit outside the range is not published.
        let bad = FakeRunner()
        let stray: (String) -> String? = { _ in #"{"level":"minor","why":"Adds alert sounds.","commits":["9999999"]}"# }
        let out = runReleaseCommand(args, runner: bad, readFile: stray)
        #expect(out.code == 1)
        #expect(out.output.hasPrefix("Not released: \(repo): the decision file does not fit the commits: "))
        #expect(bad.creates.isEmpty)
    }

    @Test("every English sentence in ReleasePublish.swift is in ReleaseRule.txt with a reason") func machineRead() throws {
        let bare = untranslatedSentences(in: try sourceLines("Sources/CherryCore/ReleasePublish.swift"), allow: "ReleaseRule")
        #expect(bare == [], "\(bare)")
    }
}
