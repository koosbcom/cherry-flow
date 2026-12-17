import CherryCore
import Foundation
import Testing

// CF-371 (T45): once a day the app asks GitHub, through the user's own gh, whether a release newer than appVersion exists.
// Every release list, repo id and page here is invented, except the official repo id the check asks by default.

/// Answers gh by the first matching prefix and records what was asked.
private final class FakeGh: CommandRunner, @unchecked Sendable {
    let answer: CommandResult
    var commands: [[String]] = []
    init(_ answer: CommandResult) { self.answer = answer }
    func run(_ args: [String], in dir: URL) -> CommandResult { commands.append(args); return answer }
}

/// The REST API's release list, with the fields the check reads and one it ignores.
private func releases(_ items: [(String, pre: Bool, draft: Bool)]) -> String {
    "[" + items.map {
        #"{"id":7,"tag_name":"\#($0.0)","prerelease":\#($0.pre),"draft":\#($0.draft),"html_url":"https://github.com/acme/cherry-flow/releases/tag/\#($0.0)"}"#
    }.joined(separator: ",") + "]"
}

private let repo = 4242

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
        let offer = await UpdateCheck.check(runner: gh, current: "0.1.0", repoID: repo)
        #expect(offer == c.expected)
        // It asks for the list of releases, never /latest, which leaves prereleases out.
        #expect(gh.commands.count == 1)
        #expect(gh.commands.first == ["gh", "api", "repositories/4242/releases?per_page=30"])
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
            #expect(await UpdateCheck.check(runner: gh, current: "0.1.0", repoID: repo) == want)
        }
        // Only a draft is newer: nothing to offer.
        let onlyDraft = FakeGh(CommandResult(status: 0, out: releases([("v9.0.0", pre: false, draft: true), ("v0.1.0", pre: true, draft: false)]), err: ""))
        #expect(await UpdateCheck.check(runner: onlyDraft, current: "0.1.0", repoID: repo) == nil)
    }

    @Test("T45 offline or an answer that is not a release list gives nothing")
    func offlineAndJunk() async {
        #expect(await UpdateCheck.check(runner: FakeGh(CommandResult(status: 1, out: "", err: "error connecting to api.github.com")), current: "0.1.0", repoID: repo) == nil)
        #expect(await UpdateCheck.check(runner: FakeGh(CommandResult(status: 0, out: "not json", err: "")), current: "0.1.0", repoID: repo) == nil)
        #expect(await UpdateCheck.check(runner: FakeGh(CommandResult(status: 0, out: releases([("nightly", pre: true, draft: false)]), err: "")), current: "0.1.0", repoID: repo) == nil)
    }

    // Round 2 (F7): the repo is found by its id, the same in every build and never read from the clone's origin.
    @Test("T45 the official repo is asked by its id, and only a github.com release page is offered")
    func repoAndPage() async {
        #expect(UpdateCheck.repoID == 1_493_186_689)
        let gh = FakeGh(CommandResult(status: 0, out: "[]", err: ""))
        _ = await UpdateCheck.check(runner: gh, current: "0.1.0")
        #expect(gh.commands == [["gh", "api", "repositories/1493186689/releases?per_page=30"]])

        #expect(UpdateCheck.isReleasePage(URL(string: "https://github.com/acme/cherry-flow/releases/tag/v0.1.1")!))
        for bad in ["http://github.com/acme/cherry-flow/releases/tag/v0.1.1", "https://evil.example/acme/cherry-flow/releases/tag/v0.1.1",
                    "https://me:pw@github.com/acme/cherry-flow/releases/tag/v0.1.1", "https://github.com/acme/cherry-flow/pulls",
                    "https://github.com/acme/cherry-flow/releases/tag/v0.1.1?x=1"] {
            #expect(!UpdateCheck.isReleasePage(URL(string: bad)!), "\(bad)")
        }
        let odd = #"[{"tag_name":"v0.2.0","prerelease":false,"draft":false,"html_url":"https://evil.example/x"}]"#
        #expect(UpdateCheck.newest(in: odd, current: "0.1.0") == .failed)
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

    // Round 1 (F3): a failed look is told apart from a list with nothing newer, so the app clears a kept offer only then.
    @Test("T45 a failed look is not a list with nothing newer")
    func lookupKinds() async {
        func look(_ r: CommandResult) async -> UpdateLookup { await UpdateCheck.lookup(runner: FakeGh(r), current: "0.1.0", repoID: repo) }
        #expect(await look(GhCase.ghMissing.result) == .failed)
        #expect(await look(GhCase.notLoggedIn.result) == .failed)
        #expect(await look(CommandResult(status: 0, out: "not json", err: "")) == .failed)
        #expect(await look(GhCase.same.result) == .upToDate)
        // The release offered yesterday is a draft again today: nothing newer.
        #expect(await look(CommandResult(status: 0, out: releases([("v0.1.1", pre: true, draft: true), ("v0.1.0", pre: true, draft: false)]), err: "")) == .upToDate)
        #expect(await look(CommandResult(status: 0, out: "[]", err: "")) == .upToDate)
        #expect(await look(GhCase.newer.result) == .offer(GhCase.newer.expected!))
    }

    // Round 1 (F4): only valid semver is read; numbers compare by their digits, and an identifier with a hyphen is a word.
    @Test("T45 invalid tags are skipped and identifiers compare as semver says")
    func strictSemver() async {
        for bad in ["v09.0.0", "v9.0.0+", "9.0.0-", "1.0.0-01", "1.0.0-a..b", "1.0.0+a..b", "01.0.0", "1.0.0-a_b", " 1.0.0", "1.0.0 "] {
            #expect(SemVer(bad) == nil, "\(bad)")
        }
        #expect(SemVer("1.0.0-0") != nil && SemVer("1.0.0-0a") != nil && SemVer("1.0.0+001") != nil && SemVer("1.0.0--1") != nil)
        #expect(SemVer("v0.2.0-0")! < SemVer("v0.2.0--1")!)
        #expect(SemVer("99999999999999999999.0.0")! > SemVer("9.0.0")!)
        #expect(SemVer("1.0.0-99999999999999999999")! > SemVer("1.0.0-9")!)
        #expect(SemVer("1.0.0-Beta")! < SemVer("1.0.0-alpha")!) // ASCII: capitals first

        let items: [(String, pre: Bool, draft: Bool)] = [("v09.0.0", pre: false, draft: false), ("v9.0.0+", pre: false, draft: false),
                                                       ("v0.2.0-0", pre: true, draft: false), ("v0.2.0--1", pre: true, draft: false)]
        for list in [items, items.reversed()] {
            let offer = await UpdateCheck.check(runner: FakeGh(CommandResult(status: 0, out: releases(list), err: "")), current: "0.1.0", repoID: repo)
            #expect(offer?.tag == "v0.2.0--1")
        }
    }

    // Round 1 (F5): tags of the same precedence differ only in build metadata; the order of the list never picks one.
    @Test("T45 a tie between tags is settled the same way in either order")
    func tieBreak() async {
        let items: [(String, pre: Bool, draft: Bool)] = [("v0.2.0+one", pre: false, draft: false), ("v0.2.0+two", pre: false, draft: false)]
        var seen: [UpdateOffer?] = []
        for list in [items, items.reversed()] {
            seen.append(await UpdateCheck.check(runner: FakeGh(CommandResult(status: 0, out: releases(list), err: "")), current: "0.1.0", repoID: repo))
        }
        #expect(seen[0] == seen[1])
        #expect(seen[0]?.tag == "v0.2.0+two")
        #expect(seen[0]?.url.absoluteString.hasSuffix("/releases/tag/v0.2.0+two") == true)
    }

    // Round 1 (F6): once a day, and a clock set back starts the day again without an extra look.
    @Test("T45 the daily check runs once a day and a clock set back brings no extra look")
    func daily() {
        #expect(dailyCheck(now: noon, last: nil) == .run)
        #expect(dailyCheck(now: noon, last: ago(23 * 60)) == .wait)
        #expect(dailyCheck(now: noon, last: ago(24 * 60)) == .run)
        #expect(dailyCheck(now: noon, last: noon) == .wait)
        // A ten-second correction back: no look, and the next look is a full day after the corrected time.
        let last = noon.addingTimeInterval(10)
        #expect(dailyCheck(now: noon, last: last) == .clockMovedBack)
        #expect(dailyCheck(now: noon.addingTimeInterval(60), last: noon) == .wait)
        #expect(dailyCheck(now: noon.addingTimeInterval(24 * 60 * 60), last: noon) == .run)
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
