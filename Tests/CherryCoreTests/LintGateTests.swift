import Foundation
import Testing
@testable import CherryCore

// CF-473: the lint gate. A card of a repo with lint goes to Done only when the repo's latest `Lint:` line on the card is
// green. Every sample is invented.

private let ci = RepoLint.configured(command: "swiftlint", check: "lint")
private func run(_ name: String = "lint", status: String? = "COMPLETED", conclusion: String?) -> TaskPRCheck {
    TaskPRCheck(name: name, status: status, conclusion: conclusion, state: nil)
}
private func said(_ texts: String...) -> [TrelloComment] {
    texts.enumerated().map { TrelloComment(at: noon.addingTimeInterval(Double($0.offset) * 60), text: $0.element) }
}

@Suite struct LintGateTests {
    @Test("S4 SUCCESS on the lint check is green") func success() {
        #expect(lintGate(lint: ci, checks: [run(conclusion: "SUCCESS"), run("tests", conclusion: "FAILURE")]) == .green)
    }

    @Test("S4 FAILURE on the lint check is red with the reason") func failure() {
        guard case .red(let why) = lintGate(lint: ci, checks: [run(conclusion: "FAILURE")]) else { Issue.record("not red"); return }
        #expect(why.contains("FAILURE"))
    }

    @Test("S4 a pending lint check is waiting") func pending() {
        #expect(lintGate(lint: ci, checks: [run(status: "IN_PROGRESS", conclusion: nil)]) == .waiting("check lint is still pending"))
        #expect(lintGate(lint: ci, checks: [run(status: "QUEUED", conclusion: nil)]) == .waiting("check lint is still pending"))
        let context = TaskPRCheck(name: "lint", status: nil, conclusion: nil, state: "PENDING")
        #expect(lintGate(lint: ci, checks: [context]) == .waiting("check lint is still pending"))
        let expected = TaskPRCheck(name: "lint", status: nil, conclusion: nil, state: "EXPECTED")
        #expect(lintGate(lint: ci, checks: [expected]) == .waiting("check lint is still pending"))
    }

    @Test("S4 SKIPPED and NEUTRAL do not prove lint: red") func skippedNeutral() {
        for conclusion in ["SKIPPED", "NEUTRAL", "CANCELLED", "TIMED_OUT", "ACTION_REQUIRED"] {
            guard case .red(let why) = lintGate(lint: ci, checks: [run(conclusion: conclusion)]) else { Issue.record("\(conclusion) not red"); continue }
            #expect(why.contains(conclusion))
        }
    }

    @Test("S4 no lint check on the head is waiting") func noCheck() {
        #expect(lintGate(lint: ci, checks: [run("tests", conclusion: "SUCCESS")]) == .waiting("lint did not run on this head"))
        #expect(lintGate(lint: ci, checks: []) == .waiting("lint did not run on this head"))
    }

    @Test("S4 two lint checks with one pending is waiting; both SUCCESS is green") func twoChecks() {
        #expect(lintGate(lint: ci, checks: [run(conclusion: "SUCCESS"), run(status: "IN_PROGRESS", conclusion: nil)]) == .waiting("check lint is still pending"))
        #expect(lintGate(lint: ci, checks: [run(conclusion: "SUCCESS"), run(conclusion: "SUCCESS")]) == .green)
        guard case .red = lintGate(lint: ci, checks: [run(status: "IN_PROGRESS", conclusion: nil), run(conclusion: "FAILURE")]) else { Issue.record("not red"); return }
    }

    @Test("S4 lint lines are written in one fixed format") func lines() {
        #expect(lintLine(repo: "o/r", head: "a1", verdict: .green) == "Lint: o/r: green @a1")
        #expect(lintLine(repo: "o/r", head: "a1", verdict: .red("check lint is FAILURE")) == "Lint: o/r: red @a1: check lint is FAILURE")
        #expect(lintLine(repo: "o/r", head: "b2", verdict: .waiting("lint did not run\non this head")) == "Lint: o/r: waiting @b2: lint did not run on this head")
        #expect(lintLine(repo: "o/r", head: "a1", verdict: .green, local: "swiftlint") == "Lint: o/r: green @a1 (local: swiftlint)")
    }

    @Test("S4 latestLint reads the repo's newest line back") func latest() throws {
        #expect(latestLint(comments: said("No lint here"), repo: "o/r") == nil)
        let one = try #require(latestLint(comments: said("Lint: o/r: green @a1", "Lint: x/y: red @c3: nope"), repo: "o/r"))
        #expect(one.sha == "a1" && one.verdict == .green && !one.local)
        let two = try #require(latestLint(comments: said("Lint: o/r: green @a1", "Done.\nLint: O/R: waiting @b2: check lint is still pending"), repo: "o/r"))
        #expect(two.sha == "b2" && two.verdict == .waiting("check lint is still pending"))
        let local = try #require(latestLint(comments: said("Lint: o/r: green @a1 (local: swiftlint)"), repo: "o/r"))
        #expect(local.verdict == .green && local.local)
        // Comments out of order still give the newest by date.
        let shuffled = [TrelloComment(at: noon, text: "Lint: o/r: red @b2: check lint is FAILURE"), TrelloComment(at: ago(5), text: "Lint: o/r: green @a1")]
        #expect(latestLint(comments: shuffled, repo: "o/r")?.sha == "b2")
        // Each written line reads back as written.
        for v in [LintVerdict.green, .red("check lint is FAILURE"), .waiting("lint did not run on this head")] {
            let back = try #require(latestLint(comments: said(lintLine(repo: "o/r", head: "d4", verdict: v)), repo: "o/r"))
            #expect(back.sha == "d4" && back.verdict == v && !back.local)
        }
    }

    @Test("S4 the done check: CI check needs a CI line, no check needs a local line") func doneProblem() {
        let local = RepoLint.configured(command: "swiftlint", check: nil)
        #expect(lintDoneProblem(repo: "o/r", lint: ci, comments: []) != nil)
        #expect(lintDoneProblem(repo: "o/r", lint: ci, comments: said("Lint: o/r: green @a1")) == nil)
        #expect(lintDoneProblem(repo: "o/r", lint: ci, comments: said("Lint: o/r: green @a1", "Lint: o/r: waiting @b2: check lint is still pending")) != nil)
        #expect(lintDoneProblem(repo: "o/r", lint: ci, comments: said("Lint: o/r: green @a1 (local: swiftlint)")) != nil)
        #expect(lintDoneProblem(repo: "o/r", lint: local, comments: said("Lint: o/r: green @a1 (local: swiftlint)")) == nil)
        #expect(lintDoneProblem(repo: "o/r", lint: local, comments: []) != nil)
        #expect(lintDoneProblem(repo: "o/r", lint: local, comments: said("Lint: o/r: green @a1")) != nil)
        #expect(lintDoneProblem(repo: "o/r", lint: .missing, comments: []) == nil)
    }

    @Test("S4 the rules block has the lint line only with the rule on") func rulesBlock() throws {
        let line = "- Run the repo's lint before you finish. If the repo's lint has no CI check, comment `Lint: <owner/repo>: green @<head sha> (local: <command>)` after it passes on the PR head."
        let on = try #require(projectRulesBlock(project: "Acme", rules: ProjectRules(lint: true, lintSince: noon)))
        #expect(on.contains(line))
        let withText = try #require(projectRulesBlock(project: "Acme", rules: ProjectRules(lint: true, lintSince: noon, text: "Keep PRs small")))
        #expect(withText.contains(line) && withText.contains("- Keep PRs small"))
        let off = try #require(projectRulesBlock(project: "Acme", rules: ProjectRules(text: "Keep PRs small")))
        #expect(!off.contains("Lint:"))
        #expect(projectRulesBlock(project: "Acme", rules: ProjectRules(release: true, releaseSince: noon)) == nil)
    }

    @Test("every English sentence in LintGate.swift is in LintGate.txt with a reason") func machineRead() throws {
        let file = packageRoot.appendingPathComponent("Tests/CherryCoreTests/Fixtures/machine-read/LintGate.txt")
        #expect(parseMachineRead(try String(contentsOf: file, encoding: .utf8)).missingReason == [])
        let bare = untranslatedSentences(in: try sourceLines("Sources/CherryCore/LintGate.swift"), allow: "LintGate")
        #expect(bare == [], "\(bare)")
    }
}
