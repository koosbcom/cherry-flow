import Foundation
import Testing
@testable import CherryCore

// CF-278: the app reads the prod card's single PR approval request, answers `approve …` or `changes: …`, and puts the fix
// card on the feature branch so its commits land in the same PR. Repos and SHAs are invented.

private let twoPRs = """
Builder | Single PR: acme/exemplo#12@abc1234
Builder | **Single PR:** acme/outro#7@0f9e8d7
PR link: https://github.com/acme/exemplo/pull/12
Checks: acme/exemplo: green
- **Checks:** acme/outro: green
Rules: acme/exemplo: dismiss stale on, last push approval off
Task: CF-901 Botão novo | commits: 1a2b3c4 | review: 2 rounds, approved
Task: CF-902 Texto do rodapé | commits: 5d6e7f8, 9a8b7c6 | review: 1 round, approved
RESULT: BLOCKED decision: approve single PR
"""

@Suite struct SinglePRApprovalTests {
    @Test("S3 lê o pedido de aprovação do PR único") func readsTheAsk() throws {
        let ask = try #require(parseSinglePRAsk(twoPRs))
        #expect(ask.prs == [SinglePRRef(repo: "acme/exemplo", number: 12, sha: "abc1234"),
                            SinglePRRef(repo: "acme/outro", number: 7, sha: "0f9e8d7")])
        #expect(ask.checks == ["acme/exemplo": true, "acme/outro": true])
        #expect(ask.conflicts.isEmpty)
        #expect(ask.rules["acme/exemplo"] == "dismiss stale on, last push approval off")
        #expect(ask.tasks.count == 2 && ask.tasks[0].hasPrefix("CF-901 Botão novo") && ask.tasks[1].hasPrefix("CF-902"))
        #expect(canApprove(ask))
        #expect(parseSinglePRAsk("Link: https://example.com\nPinned: acme/exemplo@abc1234") == nil)
        #expect(parseSinglePRAsk("Single PR: on") == nil)
    }

    @Test("S3 check vermelho ou conflito impede aprovar") func redOrConflictBlocks() throws {
        let red = try #require(parseSinglePRAsk(twoPRs.replacingOccurrences(of: "acme/outro: green", with: "acme/outro: red")))
        #expect(red.checks["acme/outro"] == false)
        #expect(!canApprove(red))
        let conflict = try #require(parseSinglePRAsk(twoPRs + "\nConflict: acme/exemplo: Sources/App.swift, README.md"))
        #expect(conflict.conflicts == ["acme/exemplo": "Sources/App.swift, README.md"])
        #expect(!canApprove(conflict))
    }

    @Test("S3 resposta approve com o head aprovado") func approveAnswer() throws {
        let one = try #require(parseSinglePRAsk("Single PR: acme/exemplo#3@abc1234\nChecks: acme/exemplo: green"))
        #expect(singlePRApproveAnswer(one) == "approve acme/exemplo@abc1234")
        #expect(singlePRApproveAnswer(try #require(parseSinglePRAsk(twoPRs))) == "approve acme/exemplo@abc1234, acme/outro@0f9e8d7")
    }

    @Test("S3 lê o merge commit") func readsMerged() {
        #expect(parseMerged("Merged: owner/repo#12@def5678") == [SinglePRRef(repo: "owner/repo", number: 12, sha: "def5678")])
        #expect(parseMerged("Builder | - **Merged:** owner/repo#12@def5678\nMerged: owner/two#4@1234567\nPinned: owner/repo@def5678")
                == [SinglePRRef(repo: "owner/repo", number: 12, sha: "def5678"), SinglePRRef(repo: "owner/two", number: 4, sha: "1234567")])
        #expect(parseMerged(twoPRs).isEmpty)
    }

    @Test("S4 resposta changes numa linha") func changesAnswer() {
        #expect(singlePRChangesAnswer("trocar o texto\ndo botão") == "changes: trocar o texto do botão")
        #expect(singlePRChangesAnswer("  \n ") == nil)
    }

    @Test("S4 correção vai para a branch da feature") func fixBranch() {
        var single = Deliverable(id: "d1", project: "exemplo", feature: "Rodapé novo", name: "Rodapé")
        single.singlePR = true
        #expect(stageFixBranch(single) == featureBranch("Rodapé novo"))
        let off = Deliverable(id: "d2", project: "exemplo", feature: "Rodapé novo", name: "Rodapé")
        #expect(stageFixBranch(off) == nil)
        var local = off
        local.stages = [Stage(kind: .local), Stage(kind: .prod)]
        #expect(stageFixBranch(local) == featureBranch("Rodapé novo"))
        local.stages[0].decided = .skipped
        #expect(stageFixBranch(local) == nil)
    }

    @Test("S3 o texto lido e as respostas ficam em inglês") func machineRead() throws {
        #expect(untranslatedSentences(in: try sourceLines("Sources/CherryCore/SinglePRApproval.swift"), allow: "SinglePR").isEmpty)
        #expect(unlocalizedLiterals(in: try sourceLines("Sources/CherryCore/SinglePRApproval.swift")).isEmpty)
    }
}
