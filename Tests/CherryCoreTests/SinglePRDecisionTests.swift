import Foundation
import Testing
@testable import CherryCore

// CF-607: an `approve single PR` ask on Decisions and the card panel says what to approve and leads to the deliverable.
// Extends SinglePRRolloutTests so the card's `swift test --filter SinglePRRolloutTests` runs these too.

private let askText = "Dispatcher | Sergio ask: Builder is blocked (decision): approve single PR"
private let note = """
Builder | Single PR: owner/repo#12@abc1234
PR link: https://github.com/owner/repo/pull/12
Checks: owner/repo: green
Task: CF-101 Add footer | commits: 1111111 | review: 1 round, PASS
"""

func singlePRDeliverable(card: String = "CF-prod", stage: CardStage = .needsYou, singlePR: Bool? = true) -> Deliverable {
    var d = Deliverable(id: "d-shop", project: "Shop", feature: "Checkout", name: "Checkout")
    d.singlePR = singlePR
    d.stages = [Stage(kind: .prod, environment: "production", defaultEnvironment: true, card: card)]
    d.cards = [card: SeenCard(title: "Prod stage", shortLink: "p1", stage: stage, started: true)]
    return d
}

/// The decision BoardSnapshot builds for the prod card from these comments.
func singlePRDecision(_ comments: [TrelloComment], card: String = "CF-prod") -> Decision {
    let ask = latestAsk(comments)
    var d = ask.map { classify(ask: $0.text, pr: nil) } ?? Decision(kind: .other)
    d.ask = ask
    d.card = TaskItem(id: card, shortLink: card, url: URL(string: "cherryflow://card/\(card)")!, project: "Shop", title: "Prod stage", list: .needsYou, status: "", running: false)
    return d
}

func rolloutComments(_ note: String?, ask: String = askText) -> [TrelloComment] {
    (note.map { [TrelloComment(at: ago(20), text: $0)] } ?? []) + [TrelloComment(at: ago(10), text: ask)]
}

extension SinglePRRolloutTests {
    @Test("CF-607 AC1 AC2 a pergunta diz o que aprovar e o que vem depois, sem opções nem resposta") func approvalQuestion() throws {
        let comments = rolloutComments(note)
        let before = singlePRDecision(comments)
        #expect(before.question.contains("approve single PR")) // what the screen showed before
        let d = withSinglePRApproval(before, deliverables: [singlePRDeliverable()]) { comments }
        #expect(d.question == "Approve: merge owner/repo#12 into its base branch, then deploy to production")
        #expect(d.reason.isEmpty)
        #expect(d.recommended == nil)
        #expect(d.alternatives.isEmpty) // no "Open the card", so no "No recommendation was given" heading either
        let a = try #require(d.singlePR)
        #expect(a.deliverable == "d-shop")
        #expect(a.prs == [.init(label: "owner/repo#12", url: URL(string: "https://github.com/owner/repo/pull/12"))])
        #expect(a.checks == [SinglePRRolloutLine(label: "Checks", value: "owner/repo: green")])
        #expect(a.canApprove && a.blockers.isEmpty)

        // Two repos name both PRs.
        let two = """
        Single PR: owner/one#1@aaaaaaa
        Single PR: owner/two#2@bbbbbbb
        Checks: owner/one: green
        Checks: owner/two: green
        """
        let many = withSinglePRApproval(singlePRDecision(rolloutComments(two)), deliverables: [singlePRDeliverable()]) { rolloutComments(two) }
        #expect(many.question == "Approve: merge owner/one#1, owner/two#2 into their base branches, then deploy to production")
    }

    @Test("CF-607 AC3 conflito, check vermelho ou mudanças pedidas dizem por que ainda não dá para aprovar") func approvalBlockers() throws {
        func blockers(_ n: String) throws -> SinglePRApprovalAsk {
            let c = rolloutComments(n)
            return try #require(withSinglePRApproval(singlePRDecision(c), deliverables: [singlePRDeliverable()]) { c }.singlePR)
        }
        let red = try blockers("Single PR: owner/repo#12@abc1234\nChecks: owner/repo: red")
        #expect(red.blockers == ["It cannot be approved yet: the checks on owner/repo are not green."])
        #expect(red.checks == [SinglePRRolloutLine(label: "Checks", value: "owner/repo: red", isProblem: true)])
        #expect(!red.canApprove)

        let conflict = try blockers("Single PR: owner/repo#12@abc1234\nChecks: owner/repo: green\nConflict: owner/repo: README.md")
        #expect(conflict.blockers == ["It cannot be approved yet: the PR conflicts with its base branch (owner/repo: README.md)."])

        let review = try blockers(note + "\nReview: owner/repo#12 CHANGES_REQUESTED")
        #expect(review.blockers == ["It cannot be approved yet: changes were requested on owner/repo#12."])

        // A later Checks: line wins over the note, as on the rollout panel.
        let later = rolloutComments(note) + [TrelloComment(at: ago(5), text: "Checks: owner/repo: red")]
        let a = try #require(withSinglePRApproval(singlePRDecision(later), deliverables: [singlePRDeliverable()]) { later }.singlePR)
        #expect(!a.canApprove)
    }

    @Test("CF-607 AC4 single PR changed, nota ausente ou inválida e entrega não encontrada ficam como hoje") func approvalFallsBack() {
        let ok = singlePRDeliverable()
        func unchanged(_ comments: [TrelloComment], _ deliverables: [Deliverable], card: String = "CF-prod", _ why: String) {
            let before = singlePRDecision(comments, card: card)
            let after = withSinglePRApproval(before, deliverables: deliverables) { comments }
            #expect(after == before, "\(why)")
            #expect(after.singlePR == nil, "\(why)")
            #expect(after.alternatives.contains { $0.action == .openCard }, "\(why)")
        }
        unchanged(rolloutComments(note, ask: "Dispatcher | Sergio ask: Builder is blocked (decision): single PR changed"), [ok], "changed")
        unchanged(rolloutComments(note, ask: "Dispatcher | Sergio ask: Builder is blocked (decision): single PR conflict"), [ok], "conflict ask")
        unchanged(rolloutComments(nil), [ok], "no note")
        unchanged(rolloutComments("Single PR: owner/repo#12"), [ok], "unreadable note")
        unchanged(rolloutComments("Single PR: owner/repo#12@abc1234\nSingle PR: owner/two"), [ok], "partly unreadable note")
        unchanged(rolloutComments(note), [], "no deliverable")
        unchanged(rolloutComments(note), [singlePRDeliverable(card: "CF-other")], "deliverable of another card")
        unchanged(rolloutComments(note), [singlePRDeliverable(stage: .moving)], "prod card not in Needs you")
        unchanged(rolloutComments(note), [singlePRDeliverable(singlePR: false)], "single PR off")

        // The comments are read only when the ask and the deliverable match.
        var read = false
        _ = withSinglePRApproval(singlePRDecision(rolloutComments(note)), deliverables: []) { read = true; return [] }
        #expect(!read)
        // Comments that hold a newer ask than the decision's do not lend it their note.
        let newer = rolloutComments(note) + [TrelloComment(at: ago(1), text: askText)]
        let stale = singlePRDecision(rolloutComments(note))
        #expect(withSinglePRApproval(stale, deliverables: [ok]) { newer }.singlePR == nil)
    }

    @Test("CF-607 F4 cada PR mostra o estado dos checks, também quando a nota não traz") func checksPerRepo() throws {
        let two = "Single PR: owner/one#1@aaaaaaa\nSingle PR: owner/two#2@bbbbbbb\nChecks: owner/one: green"
        let c = rolloutComments(two)
        let a = try #require(withSinglePRApproval(singlePRDecision(c), deliverables: [singlePRDeliverable()]) { c }.singlePR)
        #expect(a.checks == [SinglePRRolloutLine(label: "Checks", value: "owner/one: green"),
                             SinglePRRolloutLine(label: "Checks", value: "owner/two: not reported", isProblem: true)])
        // The approval rule is the rollout panel's: a repo without a Checks line does not block it.
        #expect(a.canApprove == (pendingRollout(comments: c)?.choice.canApprove ?? false))
    }

    @Test("CF-607 F5 F6 um novo pedido sem nota nova ou um PR número 0 ficam como hoje") func staleOrZeroNote() {
        let ok = singlePRDeliverable()
        // A second ask with no answer and no note between the two asks: the old note is not this ask's.
        let again = rolloutComments(note) + [TrelloComment(at: ago(2), text: askText)]
        #expect(withSinglePRApproval(singlePRDecision(again), deliverables: [ok]) { again }.singlePR == nil)
        // A fresh note between the two asks is this ask's.
        let fresh = again.dropLast() + [TrelloComment(at: ago(5), text: note), TrelloComment(at: ago(2), text: askText)]
        #expect(withSinglePRApproval(singlePRDecision(Array(fresh)), deliverables: [ok]) { Array(fresh) }.singlePR != nil)
        // A note posted after the active ask is not this ask's note (the decider's rule): the decision stays as it was.
        let after = [TrelloComment(at: ago(10), text: askText), TrelloComment(at: ago(5), text: note)]
        let asked = singlePRDecision(after)
        #expect(withSinglePRApproval(asked, deliverables: [ok]) { after } == asked)

        let zero = rolloutComments("Single PR: owner/repo#0@abc1234\nChecks: owner/repo: green")
        let before = singlePRDecision(zero)
        #expect(withSinglePRApproval(before, deliverables: [ok]) { zero } == before)
    }

    @Test("CF-607 F1 a pergunta cabe em duas linhas da lista, em en e pt-BR") func questionFitsTheList() throws {
        let key = "Approve: merge %@ into its base branch, then deploy to production"
        let entry = try DecisionsLocalizationTests.strings()[key] as? [String: Any]
        let pt = (((entry?["localizations"] as? [String: Any])?["pt-BR"] as? [String: Any])?["stringUnit"] as? [String: Any])?["value"] as? String
        // The list row is about 290 points wide, some 40 characters a line at its size; the row no longer cuts it either way.
        for text in [key, try #require(pt)].map({ $0.replacingOccurrences(of: "%@", with: "owner/repo#12") }) {
            #expect(text.count <= 80, "\(text)")
            #expect(text.contains("owner/repo#12"))
        }
        #expect(pt?.contains("deploy de produção") == true)
    }

    @Test("CF-607 F8 Decisões e Entregas mostram o mesmo estado do PR") func sameStateAsDeliverables() throws {
        let red = "Builder | Single PR: owner/repo#12@abc1234\nChecks: owner/repo: red"
        let green = "Dispatcher | Single PR: owner/repo#12@abc1234\nChecks: owner/repo: green"
        let c = [TrelloComment(at: ago(40), text: red), TrelloComment(at: ago(30), text: askText),
                 TrelloComment(at: ago(20), text: green), TrelloComment(at: ago(10), text: askText)]
        let panel = try #require(pendingRollout(comments: c)) // what Deliverables shows
        let a = try #require(withSinglePRApproval(singlePRDecision(c), deliverables: [singlePRDeliverable()]) { c }.singlePR)
        #expect(a.canApprove == panel.choice.canApprove)
        #expect(!a.canApprove)
        #expect(Array(a.checks.prefix(panel.choice.checks.count)) == panel.choice.checks)
    }

    @Test("CF-607 F9 a nota mais nova depois do pedido anterior sem SHA tira o atalho") func newestNoteWithoutSHA() {
        let c = [TrelloComment(at: ago(40), text: "Builder | Single PR: owner/repo#12@abc1234\nChecks: owner/repo: green"),
                 TrelloComment(at: ago(30), text: askText),
                 TrelloComment(at: ago(20), text: "Dispatcher | Single PR: owner/repo#34"),
                 TrelloComment(at: ago(10), text: askText)]
        let before = singlePRDecision(c)
        let after = withSinglePRApproval(before, deliverables: [singlePRDeliverable()]) { c }
        #expect(after.singlePR == nil)
        #expect(after == before)
    }

    @Test("CF-607 F9 PRs e SHAs diferentes dos do painel Aprovar PR único tiram o atalho") func notePairsDifferFromPanel() throws {
        // The panel prefers the Builder note (#12@abc1234); the newest note for this ask names another head.
        let c = [TrelloComment(at: ago(30), text: askText),
                 TrelloComment(at: ago(25), text: "Builder | Single PR: owner/repo#12@abc1234\nChecks: owner/repo: green"),
                 TrelloComment(at: ago(20), text: "Dispatcher | Single PR: owner/repo#12@def5678\nChecks: owner/repo: green"),
                 TrelloComment(at: ago(10), text: askText)]
        let panel = try #require(pendingRollout(comments: c))
        #expect(panel.choice.prs == [SinglePRRef(repo: "owner/repo", number: 12, sha: "abc1234")])
        let before = singlePRDecision(c)
        #expect(withSinglePRApproval(before, deliverables: [singlePRDeliverable()]) { c } == before)
    }

    @Test("CF-607 F2 Revisar e aprovar tira o filtro de outro projeto e mantém o certo") func projectFilter() {
        let d = singlePRDeliverable()
        #expect(projectShowing(d, selected: nil) == nil)
        #expect(projectShowing(d, selected: "Shop") == "Shop")
        #expect(projectShowing(d, selected: "Garden") == "Shop")
    }

    @Test("CF-607 AC5 Abrir o cartão só fala em Trello no quadro do Trello") func openCardDetail() {
        let d = classify(ask: "Builder is blocked (decision): something else", pr: URL(string: "https://github.com/owner/repo/pull/3"))
        #expect(onBoard(d, trello: true) == d)
        let cherry = onBoard(d, trello: false)
        let open = cherry.alternatives.first { $0.action == .openCard }
        #expect(open?.label == "Open the card")
        #expect(open?.detail == "Read everything on the card.")
        #expect(open?.key == "Open the card")
        #expect(cherry.alternatives.filter { $0.action != .openCard } == d.alternatives.filter { $0.action != .openCard })
        // "Open the list" also opens the card but keeps its own detail.
        let access = classify(ask: "these cards wait in To Do for access: a key", pr: nil)
        #expect(onBoard(access, trello: false).recommended == access.recommended)
    }
}

extension DecisionsCoreTextTests {
    @Test("CF-607 AC6 pergunta, motivos e Leia tudo no cartão são texto do app") func singlePRApprovalText() throws {
        let blocked = "Single PR: owner/repo#12@abc1234\nChecks: owner/repo: red\nConflict: owner/repo: README.md\nReview: owner/repo#12 CHANGES_REQUESTED"
        let shown = withCoreText(Self.pt) { () -> [Decision] in
            [note, blocked, "Single PR: owner/one#1@aaaaaaa\nSingle PR: owner/two#2@bbbbbbb"].map { n in
                let c = rolloutComments(n)
                return withSinglePRApproval(singlePRDecision(c), deliverables: [singlePRDeliverable()]) { c }
            }
        }
        translated(shown.map(\.question), "question")
        let a = try #require(shown[1].singlePR)
        #expect(a.blockers.count == 3)
        translated(a.blockers, "blockers")
        #expect(shown[0].question.contains("owner/repo#12"))

        let open = withCoreText(Self.pt) { onBoard(classify(ask: "Builder is blocked (decision): x", pr: nil), trello: false) }.alternatives.first { $0.action == .openCard }
        translated([open?.detail ?? ""], "open the card")
        #expect(open?.key == "Open the card")
    }
}
