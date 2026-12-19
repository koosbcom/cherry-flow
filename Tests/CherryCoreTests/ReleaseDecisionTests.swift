import Foundation
import Testing
@testable import CherryCore

// CF-406: the release level, the next tag and the notes, decided from the commits and an agent's reply.

private let fix = ReleaseCommit(sha: "a1b2c3d4e5f60718293a4b5c6d7e8f9012345678", subject: "fix: the sidebar keeps its width", body: "")
private let feat = ReleaseCommit(sha: "b2c3d4e5f60718293a4b5c6d7e8f901234567890", subject: "feat: sounds for alerts", body: "Adds one sound per event.")
private let breaking = ReleaseCommit(sha: "c3d4e5f60718293a4b5c6d7e8f9012345678901a", subject: "fix: card ids are read from the file name",
                                     body: "BREAKING CHANGE: old card files must be renamed.")
private let range = [fix, feat, breaking]

private func reply(_ level: String, _ why: String, _ shas: [String]) -> String {
    let list = shas.map { "\"\($0)\"" }.joined(separator: ",")
    return #"{"level":"\#(level)","why":"\#(why)","commits":[\#(list)]}"#
}

@Suite struct ReleaseDecisionTests {
    @Test("S3 minor after v1.4.2 gives v1.5.0") func minorBump() {
        #expect(nextReleaseTag(tags: ["v1.4.2", "v1.4.1", "v1.3.0"], level: .minor) == "v1.5.0")
        #expect(nextReleaseTag(tags: ["v1.4.2"], level: .patch) == "v1.4.3")
        #expect(nextReleaseTag(tags: ["v1.4.2"], level: .major) == "v2.0.0")
    }

    @Test("latest older than the highest tag still goes above the highest") func aboveTheHighest() {
        // The first tag in the list (what `gh release list` marks Latest) is older than v2.1.0.
        #expect(nextReleaseTag(tags: ["v1.9.0", "v2.1.0", "nightly", "v2.0.5"], level: .patch) == "v2.1.1")
        // A prerelease is the highest: the next tag goes above it, not just above its core.
        #expect(nextReleaseTag(tags: ["v1.0.0", "v1.1.0-rc.1"], level: .patch) == "v1.1.1")
        #expect(nextReleaseTag(tags: ["v10.0.0", "v9.9.9"], level: .minor) == "v10.1.0")
    }

    @Test("no semver tag starts at v0.1.0; v-less tags keep no v") func firstTag() {
        #expect(nextReleaseTag(tags: [], level: .patch) == "v0.1.0")
        #expect(nextReleaseTag(tags: ["nightly", "v1", "1.2"], level: .minor) == "v0.1.0")
        #expect(nextReleaseTag(tags: [], level: .major) == "v1.0.0")
        #expect(nextReleaseTag(tags: ["1.4.2", "1.3.0"], level: .minor) == "1.5.0")
        #expect(nextReleaseTag(tags: ["1.4.2", "v1.3.0"], level: .patch) == "1.4.3")
    }

    @Test("S3 BREAKING CHANGE raises patch to major and the notes say so") func breakingFloor() throws {
        #expect(releaseFloor([fix, feat]) == nil)
        #expect(releaseFloor(range) == .major)
        #expect(releaseFloor([ReleaseCommit(sha: "d4e5f60718293a4b", subject: "feat(api)!: drop the old route", body: "")]) == .major)

        let decision = try parseReleaseDecision(reply("patch", "Only fixes.", ["a1b2c3d", "c3d4e5f"]), range: range).get()
        #expect(decision.level == .patch)
        #expect(decision.commits.map(\.sha) == [fix.sha, breaking.sha])
        let floor = releaseFloor(range)
        #expect(finalReleaseLevel(decision: decision, floor: floor) == .major)
        let notes = releaseNotes(decision: decision, floor: floor, range: range)
        #expect(notes.hasPrefix("Level: major (agent chose patch; raised by BREAKING CHANGE in c3d4e5f)\n"))
        #expect(notes.contains("Only fixes."))
        #expect(notes.contains("- a1b2c3d fix: the sidebar keeps its width"))
        #expect(notes.contains("- c3d4e5f fix: card ids are read from the file name"))

        // No divergence: the level line says only the level.
        let agreed = try parseReleaseDecision(reply("minor", "Adds alert sounds.", ["b2c3d4e"]), range: [fix, feat]).get()
        #expect(releaseNotes(decision: agreed, floor: releaseFloor([fix, feat]), range: [fix, feat]).hasPrefix("Level: minor\n"))
    }

    @Test("decision citing a commit outside the range is refused") func outsideRange() {
        guard case .failure(let p) = parseReleaseDecision(reply("patch", "Fixes.", ["a1b2c3d", "ffffff0"]), range: range) else {
            Issue.record("accepted"); return
        }
        #expect(p.message.contains("ffffff0"))
        #expect(throws: ReplyProblem.self) { try parseReleaseDecision(reply("patch", "Fixes.", []), range: range).get() }
        #expect(throws: ReplyProblem.self) { try parseReleaseDecision(reply("patch", "  ", ["a1b2c3d"]), range: range).get() }
    }

    @Test("major without a reason is refused") func majorNeedsReason() throws {
        #expect(throws: ReplyProblem.self) { try parseReleaseDecision(reply("major", "Breaks.", ["c3d4e5f"]), range: range).get() }
        let ok = try parseReleaseDecision(reply("major", "Old card files must be renamed by hand.", ["c3d4e5f"]), range: range).get()
        #expect(ok.level == .major)
    }

    @Test("invalid JSON or unknown level is refused") func invalid() throws {
        #expect(throws: ReplyProblem.self) { try parseReleaseDecision(#"{"level":"minor","why":"x","#, range: range).get() }
        #expect(throws: ReplyProblem.self) { try parseReleaseDecision(reply("huge", "Big change here.", ["a1b2c3d"]), range: range).get() }
        #expect(throws: ReplyProblem.self) { try parseReleaseDecision("[1,2]", range: range).get() }
        // A fenced reply is still read.
        let fenced = "```json\n" + reply("minor", "Adds alert sounds.", ["b2c3d4e"]) + "\n```"
        #expect(try parseReleaseDecision(fenced, range: range).get().level == .minor)
    }

    @Test("the prompt lists each commit with a short sha and a cut body, and asks only for the JSON") func prompt() {
        let long = ReleaseCommit(sha: "e5f60718293a4b5c6d7e", subject: "docs: a long one", body: String(repeating: "x", count: 400))
        let p = releaseLevelPrompt(repo: "acme/widgets", previousTag: "v1.4.2", commits: [fix, long])
        #expect(p.contains("acme/widgets"))
        #expect(p.contains("v1.4.2"))
        #expect(p.contains("a1b2c3d fix: the sidebar keeps its width"))
        #expect(!p.contains(fix.sha))
        #expect(p.contains(String(repeating: "x", count: 300)))
        #expect(!p.contains(String(repeating: "x", count: 301)))
        #expect(p.contains(#"{"level":"#))
        #expect(releaseLevelPrompt(repo: "acme/widgets", previousTag: nil, commits: [fix]).contains("no release yet"))
    }

    @Test("F1 components past Int.max still count and still go up") func hugeComponents() {
        #expect(nextReleaseTag(tags: ["v99999999999999999999.0.0", "v9.0.0"], level: .patch) == "v99999999999999999999.0.1")
        #expect(nextReleaseTag(tags: ["v1.2.9223372036854775807"], level: .patch) == "v1.2.9223372036854775808")
        #expect(nextReleaseTag(tags: ["v99.9.9"], level: .major) == "v100.0.0")
        #expect(nextReleaseTag(tags: ["1.99.3"], level: .minor) == "1.100.0")
    }

    @Test("F2 the notes name a breaking commit the agent did not cite") func uncitedBreaking() throws {
        let decision = try parseReleaseDecision(reply("minor", "Adds alert sounds.", ["b2c3d4e"]), range: range).get()
        let notes = releaseNotes(decision: decision, floor: releaseFloor(range), range: range)
        #expect(notes.hasPrefix("Level: major (agent chose minor; raised by BREAKING CHANGE in c3d4e5f)\n"))
        #expect(!notes.contains("- c3d4e5f"))
    }

    @Test("F3 F4 trailing comma, half a fence and a number in commits are refused") func strictReply() {
        let numeric = ReleaseCommit(sha: "1234567890abcdef", subject: "fix: numbers", body: "")
        #expect(throws: ReplyProblem.self) {
            try parseReleaseDecision(#"{"level":"minor","why":"Adds alert sounds.","commits":["b2c3d4e"],}"#, range: range).get()
        }
        #expect(throws: ReplyProblem.self) { try parseReleaseDecision("```json\n" + reply("minor", "Adds sounds.", ["b2c3d4e"]), range: range).get() }
        #expect(throws: ReplyProblem.self) { try parseReleaseDecision(reply("minor", "Adds sounds.", ["b2c3d4e"]) + "\n```", range: range).get() }
        #expect(throws: ReplyProblem.self) {
            try parseReleaseDecision(#"{"level":"patch","why":"Fixes numbers.","commits":[1234567]}"#, range: [numeric]).get()
        }
        #expect(throws: Never.self) { try parseReleaseDecision(reply("patch", "Fixes numbers.", ["1234567"]), range: [numeric]).get() }
    }

    @Test("F5 commits sharing seven characters get longer, distinct references the parser accepts") func distinctShortShas() throws {
        let one = ReleaseCommit(sha: "abcdef01aaaa", subject: "fix: one", body: "")
        let two = ReleaseCommit(sha: "abcdef02bbbb", subject: "fix: two", body: "")
        #expect(releaseShortShas([one, two, fix]) == ["abcdef01", "abcdef02", "a1b2c3d"])
        let p = releaseLevelPrompt(repo: "acme/widgets", previousTag: "v1.0.0", commits: [one, two])
        #expect(p.contains("- abcdef01 fix: one") && p.contains("- abcdef02 fix: two"))
        let d = try parseReleaseDecision(reply("patch", "Two fixes.", ["abcdef01", "abcdef02"]), range: [one, two]).get()
        #expect(d.commits == [one, two])
        #expect(releaseNotes(decision: d, floor: nil, range: [one, two]).contains("- abcdef02 fix: two"))
    }

    @Test("F6 BREAKING-CHANGE with a hyphen does not raise the floor") func hyphenNotBreaking() {
        #expect(releaseFloor([ReleaseCommit(sha: "d4e5f607", subject: "fix: x", body: "BREAKING-CHANGE: nope")]) == nil)
    }

    @Test("F7 the prompt asks for why in English") func whyInEnglish() {
        #expect(releaseLevelPrompt(repo: "acme/widgets", previousTag: nil, commits: [fix]).contains(#"Write "why" in English"#))
    }

    @Test("F8 a reply sent again between the retry markers is read") func retryMarkers() throws {
        let problem = parseReleaseDecision("not json", range: range)
        guard case .failure(let p) = problem else { Issue.record("accepted"); return }
        #expect(retryPrompt(p).contains(replyStart))
        let again = "Fixed.\n\(replyStart)\n" + reply("minor", "Adds alert sounds.", ["b2c3d4e"]) + "\n\(replyEnd)\n"
        #expect(try parseReleaseDecision(again, range: range).get().commits == [feat])
    }

    @Test("F3 round 2: a closing fence on the JSON line and a trailing comma past 64 levels are refused") func strictRound2() {
        #expect(throws: ReplyProblem.self) { try parseReleaseDecision("```json\n" + reply("minor", "Adds sounds.", ["b2c3d4e"]) + "```", range: range).get() }
        let deep = String(repeating: "[", count: 70) + "1," + String(repeating: "]", count: 70)
        #expect(throws: ReplyProblem.self) {
            try parseReleaseDecision(#"{"level":"minor","why":"Adds alert sounds.","commits":["b2c3d4e"],"x":\#(deep)}"#, range: range).get()
        }
        #expect(throws: Never.self) { try parseReleaseDecision("```json\n" + reply("minor", "Adds sounds.", ["b2c3d4e"]) + "\n  ```  ", range: range).get() }
    }

    @Test("F9 a marker quoted inside why does not switch to the retry reader") func markerInsideWhy() throws {
        let d = try parseReleaseDecision(reply("patch", "Fixes rendering of === REPLY === in error messages.", ["a1b2c3d"]), range: range).get()
        #expect(d.why == "Fixes rendering of === REPLY === in error messages.")
    }

    @Test("every English sentence in ReleaseDecision.swift is in ReleaseRule.txt with a reason") func machineRead() throws {
        let file = packageRoot.appendingPathComponent("Tests/CherryCoreTests/Fixtures/machine-read/ReleaseRule.txt")
        #expect(parseMachineRead(try String(contentsOf: file, encoding: .utf8)).missingReason == [])
        let bare = untranslatedSentences(in: try sourceLines("Sources/CherryCore/ReleaseDecision.swift"), allow: "ReleaseRule")
        #expect(bare == [], "\(bare)")
    }
}
