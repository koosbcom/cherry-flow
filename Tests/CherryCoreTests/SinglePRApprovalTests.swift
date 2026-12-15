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

    @Test("S3 negrito nos campos de Checks e Conflict") func boldFields() throws {
        let base = "Single PR: acme/exemplo#3@abc1234\n"
        let green = try #require(parseSinglePRAsk(base + "**Checks:** **acme/exemplo**: **green**"))
        #expect(green.checks == ["acme/exemplo": true] && canApprove(green))
        let red = try #require(parseSinglePRAsk(base + "**Checks:** **acme/exemplo**: red"))
        #expect(red.checks == ["acme/exemplo": false] && !canApprove(red))
        let conflict = try #require(parseSinglePRAsk(base + "**Conflict:** **acme/exemplo**: README.md"))
        #expect(conflict.conflicts == ["acme/exemplo": "README.md"] && !canApprove(conflict))
    }

    @Test("S3 um red na nota continua bloqueando e green é o valor inteiro") func redSticks() throws {
        let base = "Single PR: acme/exemplo#3@abc1234\n"
        let both = try #require(parseSinglePRAsk(base + "Checks: acme/exemplo: red\nChecks: acme/exemplo: green"))
        #expect(!canApprove(both))
        let greenish = try #require(parseSinglePRAsk(base + "Checks: acme/exemplo: greenish"))
        #expect(!canApprove(greenish))
    }

    @Test("S3 referência inválida não é cortada nem aprovada") func invalidRef() throws {
        let bad = try #require(parseSinglePRAsk("Single PR: acme/exemplo#3@abc1234\nSingle PR: acme/outro#4@abc1234Z\nChecks: acme/exemplo: green"))
        #expect(bad.prs == [SinglePRRef(repo: "acme/exemplo", number: 3, sha: "abc1234")])
        #expect(bad.invalid == ["acme/outro#4@abc1234Z"])
        #expect(!canApprove(bad))
        let onlyBad = try #require(parseSinglePRAsk("Single PR: acme/outro#4@abc1234Z"))
        #expect(onlyBad.prs.isEmpty && !canApprove(onlyBad))
        #expect(parseMerged("Merged: owner/repo#12@def5678Z").isEmpty)
        #expect(parseMerged("Merged: `owner/repo#12@def5678`") == [SinglePRRef(repo: "owner/repo", number: 12, sha: "def5678")])
    }

    @Test("S3 só tira negrito e crase em pares") func pairedMarkdownOnly() throws {
        let base = "Single PR: acme/exemplo#3@abc1234\n"
        let tick = try #require(parseSinglePRAsk(base + "Checks: acme/exemplo: green`"))
        #expect(tick.checks == ["acme/exemplo": false] && !canApprove(tick))
        let wrapped = try #require(parseSinglePRAsk(base + "Checks: `acme/exemplo`: `green`\nSingle PR: **acme/outro#4@abc1234**"))
        #expect(wrapped.checks == ["acme/exemplo": true] && wrapped.prs.count == 2 && canApprove(wrapped))
        let loose = try #require(parseSinglePRAsk(base + "Single PR: acme/outro#4@abc1234`"))
        #expect(loose.invalid == ["acme/outro#4@abc1234`"] && !canApprove(loose))
        #expect(parseMerged("Merged: acme/outro#4@abc1234`").isEmpty)
        #expect(parseMerged("**Merged:** **acme/outro#4@abc1234**") == [SinglePRRef(repo: "acme/outro", number: 4, sha: "abc1234")])
        let star = try #require(parseSinglePRAsk(base + "Conflict: acme/exemplo: *notes.md, README.md"))
        #expect(star.conflicts == ["acme/exemplo": "*notes.md, README.md"])
        let boldList = try #require(parseSinglePRAsk(base + "- **Conflict:** acme/exemplo: **a.md, b.md**"))
        #expect(boldList.conflicts == ["acme/exemplo": "a.md, b.md"])
    }

    @Test("S3 linha inteira em negrito, espaço antes de dois-pontos e campo em crase") func wholeLineBoldAndSpacedLabels() throws {
        let base = "Single PR: acme/exemplo#3@abc1234\n"
        let badBold = try #require(parseSinglePRAsk(base + "**Single PR: acme/outro#4@abc1234Z**"))
        #expect(badBold.invalid == ["acme/outro#4@abc1234Z"] && !canApprove(badBold))
        let code = try #require(parseSinglePRAsk(base + "Conflict: acme/exemplo: `*notes.md*`"))
        #expect(code.conflicts == ["acme/exemplo": "*notes.md*"])
        let spacedChecks = try #require(parseSinglePRAsk(base + "Checks : acme/exemplo: red"))
        #expect(spacedChecks.checks == ["acme/exemplo": false] && !canApprove(spacedChecks))
        let spacedConflict = try #require(parseSinglePRAsk(base + "Conflict : acme/exemplo: README.md"))
        #expect(spacedConflict.conflicts == ["acme/exemplo": "README.md"] && !canApprove(spacedConflict))
        let boldChecks = try #require(parseSinglePRAsk(base + "**Checks:** **acme/exemplo: red**"))
        #expect(boldChecks.checks == ["acme/exemplo": false] && !canApprove(boldChecks))
        let boldConflict = try #require(parseSinglePRAsk(base + "**Conflict:** **acme/exemplo: README.md**"))
        #expect(boldConflict.conflicts == ["acme/exemplo": "README.md"] && !canApprove(boldConflict))
        let wholeChecks = try #require(parseSinglePRAsk(base + "**Checks: acme/exemplo: red**"))
        #expect(!canApprove(wholeChecks))
        let boldList = try #require(parseSinglePRAsk(base + "Conflict: acme/exemplo: **a.md**, **b.md**"))
        #expect(boldList.conflicts == ["acme/exemplo": "**a.md**, **b.md**"])
    }

    @Test("S4 changes mantém os espaços de cada linha") func changesKeepsSpaces() {
        #expect(singlePRChangesAnswer("Trocar \"A  B\" por \"A B\"") == "changes: Trocar \"A  B\" por \"A B\"")
        #expect(singlePRChangesAnswer("  primeira\n\n  segunda  \r\n") == "changes: primeira segunda")
    }

    @Test("S3 o texto lido e as respostas ficam em inglês") func machineRead() throws {
        #expect(untranslatedSentences(in: try sourceLines("Sources/CherryCore/SinglePRApproval.swift"), allow: "SinglePR").isEmpty)
        #expect(unlocalizedLiterals(in: try sourceLines("Sources/CherryCore/SinglePRApproval.swift")).isEmpty)
    }
}
