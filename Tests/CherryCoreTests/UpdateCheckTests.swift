import CherryCore
import Foundation
import Testing

// CF-371 (T45): once a day the app asks GitHub, through the user's own gh, whether a release newer than appVersion exists.
// Every release list and the repo here are invented.

/// Answers gh by the first matching prefix and records what was asked.
private final class FakeGh: CommandRunner, @unchecked Sendable {
    let answer: CommandResult
    var commands: [[String]] = []
    init(_ answer: CommandResult) { self.answer = answer }
    func run(_ args: [String], in dir: URL) -> CommandResult { commands.append(args); return answer }
}

private func releases(_ items: [(String, pre: Bool, draft: Bool)]) -> String {
    "[" + items.map { #"{"tagName":"\#($0.0)","isPrerelease":\#($0.pre),"isDraft":\#($0.draft)}"# }.joined(separator: ",") + "]"
}

private let repo = "acme/cherry-flow"

private let listing = releases([("v0.1.1", pre: true, draft: false), ("v0.1.0", pre: true, draft: false)])

enum GhCase: String, CaseIterable, CustomTestStringConvertible, Sendable {
    case newer, same, ghMissing, notLoggedIn
    var testDescription: String { rawValue }
    var result: CommandResult {
        switch self {
        case .newer: CommandResult(status: 0, out: listing, err: "")
        case .same: CommandResult(status: 0, out: releases([("v0.1.0", pre: true, draft: false)]), err: "")
        case .ghMissing: CommandResult(status: 127, out: "", err: "env: gh: No such file or directory")
        case .notLoggedIn: CommandResult(status: 4, out: "", err: "To get started with GitHub CLI, please run:  gh auth login")
        }
    }
    var expected: UpdateOffer? {
        self == .newer ? UpdateOffer(tag: "v0.1.1", url: URL(string: "https://github.com/acme/cherry-flow/releases/tag/v0.1.1")!) : nil
    }
}

@Suite struct UpdateCheckTests {
    @Test("T45 update check", arguments: GhCase.allCases)
    func t45(_ c: GhCase) async {
        let gh = FakeGh(c.result)
        let offer = await UpdateCheck.check(runner: gh, current: "0.1.0", repo: repo)
        #expect(offer == c.expected)
        // It asks for the list of releases, never /latest, which leaves prereleases out.
        #expect(gh.commands.count == 1)
        #expect(gh.commands.first?.starts(with: ["gh", "release", "list", "--repo", "acme/cherry-flow"]) == true)
        #expect(gh.commands.first?.contains { $0.contains("latest") } == false)
    }

    @Test("T45 a newer draft is ignored, and the order of the list does not change the answer")
    func draftsAndOrder() async {
        let items: [(String, pre: Bool, draft: Bool)] = [
            ("v0.3.0", pre: false, draft: true), ("v0.1.0", pre: true, draft: false),
            ("v0.2.0-rc.1", pre: true, draft: false), ("v0.1.1", pre: false, draft: false), ("v0.2.0-beta.2", pre: true, draft: false),
        ]
        let want = UpdateOffer(tag: "v0.2.0-rc.1", url: URL(string: "https://github.com/acme/cherry-flow/releases/tag/v0.2.0-rc.1")!)
        for shuffle in [items, items.reversed(), [items[3], items[0], items[4], items[2], items[1]]] {
            let gh = FakeGh(CommandResult(status: 0, out: releases(shuffle), err: ""))
            #expect(await UpdateCheck.check(runner: gh, current: "0.1.0", repo: repo) == want)
        }
        // Only a draft is newer: nothing to offer.
        let onlyDraft = FakeGh(CommandResult(status: 0, out: releases([("v9.0.0", pre: false, draft: true), ("v0.1.0", pre: true, draft: false)]), err: ""))
        #expect(await UpdateCheck.check(runner: onlyDraft, current: "0.1.0", repo: repo) == nil)
    }

    @Test("T45 offline or an answer that is not a release list gives nothing")
    func offlineAndJunk() async {
        #expect(await UpdateCheck.check(runner: FakeGh(CommandResult(status: 1, out: "", err: "error connecting to api.github.com")), current: "0.1.0", repo: repo) == nil)
        #expect(await UpdateCheck.check(runner: FakeGh(CommandResult(status: 0, out: "not json", err: "")), current: "0.1.0", repo: repo) == nil)
        #expect(await UpdateCheck.check(runner: FakeGh(CommandResult(status: 0, out: releases([("nightly", pre: true, draft: false)]), err: "")), current: "0.1.0", repo: repo) == nil)
    }

    @Test("T45 only a plain owner/name repo is asked about")
    func repoShape() async {
        #expect(UpdateCheck.isRepo("acme/cherry-flow"))
        for bad in ["", "acme", "acme/cherry/flow", "/cherry-flow", "acme/", "-x/cherry-flow", "acme/cherry flow", "https://github.com/acme/cherry-flow"] {
            #expect(!UpdateCheck.isRepo(bad), "\(bad)")
        }
        let gh = FakeGh(CommandResult(status: 0, out: listing, err: ""))
        #expect(await UpdateCheck.check(runner: gh, current: "0.1.0", repo: "acme") == nil)
        #expect(gh.commands.isEmpty)
    }

    @Test("T45 versions compare by semver, prereleases included, with or without the v")
    func semver() {
        func v(_ s: String) -> SemVer { SemVer(s)! }
        #expect(v("v0.1.1") > v("0.1.0"))
        #expect(v("0.1.0") == v("v0.1.0"))
        #expect(v("0.10.0") > v("0.9.9"))
        #expect(v("1.0.0-alpha") < v("1.0.0"))
        #expect(v("1.0.0-alpha") < v("1.0.0-alpha.1"))
        #expect(v("1.0.0-alpha.1") < v("1.0.0-alpha.beta"))
        #expect(v("1.0.0-beta.2") < v("1.0.0-beta.11"))
        #expect(v("1.0.0-rc.1") < v("1.0.0"))
        #expect(v("1.0.0+build.5") == v("1.0.0"))
        #expect(SemVer("nightly") == nil)
        #expect(SemVer("1.2") == nil)
        #expect(SemVer("v1.2.x") == nil)
    }

    @Test("T45 a closed line stays closed for that tag and comes back for a newer one")
    func closedLine() {
        let offer = UpdateOffer(tag: "v0.1.1", url: URL(string: "https://github.com/acme/cherry-flow/releases/tag/v0.1.1")!)
        #expect(updateLineShows(offer: offer, dismissedTag: nil))
        #expect(!updateLineShows(offer: offer, dismissedTag: "v0.1.1"))
        #expect(!updateLineShows(offer: offer, dismissedTag: "v0.2.0"))
        #expect(updateLineShows(offer: offer, dismissedTag: "v0.1.0"))
        #expect(updateLineShows(offer: offer, dismissedTag: "not-a-version"))
        #expect(!updateLineShows(offer: nil, dismissedTag: nil))
    }

    @Test("T45 the update files show no English the Update table doesn't translate")
    func localized() throws {
        for file in ["Sources/CherryFlow/AppModel+Update17.swift", "Sources/CherryFlow/OverviewView.swift"] {
            let lines = try sourceLines(file)
            #expect(unlocalizedLiterals(in: lines) == [], "\(file)")
            #expect(untranslatedSentences(in: lines, allow: "Shell") == [], "\(file)")
        }
    }
}
