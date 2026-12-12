import Foundation
import Testing
@testable import CherryCore

/// Invented inputs for every prompt of the feature flow, Add project and the helpers, built the same way for each language.
enum PromptSamples {
    static let file = FeatureFile(id: "f1", name: "brief.pdf", path: "/tmp/cherry/brief.pdf", bytes: 2_048, addedAt: noon)
    static let deliverable = DeliverableDraft(feature: "Saved carts", name: "Saved carts", promise: "Carts survive a restart",
                                              scenarios: [AcceptanceScenario(id: "S1", text: "I open the shop, add a book, restart, I see the book"),
                                                          AcceptanceScenario(id: "S2", text: "I open the cart, empty it, restart, I see it empty")],
                                              runsIn: .production, outOfScope: ["Gift cards"], steps: "1. Open the shop", link: "https://shop.example")
    static let staged: [StageChoice] = [StageChoice(kind: .local, on: true), StageChoice(kind: .prod, on: true, environment: "production")]
    static let plan = FeaturePlan(cards: [
        CardDraft(ref: "D1", title: "[Shop] Keep the cart", repo: "acme/shop-api", desc: "Topic: Saved carts\nRepo: acme/shop-api\nDepends on: none\n\n## Acceptance criteria\n- tests pass",
                  scenarios: ["S1", "S2"]),
    ])
    static let past = [PastCard(id: "CF-12", project: "Shop", repo: "acme/shop-api", type: "build", title: "[Shop] Cart badge", agents: 3_600, you: 1_800, done: true)]
    static let context = HelperContext(title: "[Shop] Keep the cart", link: "https://trello.example/c/abc12345", desc: "Topic: Saved carts", ask: "Pick a storage",
                                       repo: "acme/shop-api", folder: "/w/shop-api", pr: URL(string: "https://github.com/acme/shop-api/pull/3"),
                                       comments: [TrelloComment(at: noon, text: "Builder: blocked on storage")], review: "F1 the cart is lost")
    static let facts = DecisionFacts(project: "Shop", feature: "Saved carts", deliverable: "Saved carts", task: "[Shop] Keep the cart", repo: "acme/shop-api")
    static let cards = [HelperCard(id: "c1", shortLink: "abc12345", title: "[Shop] Keep the cart", list: "Done", desc: "Topic: Saved carts\nRepo: acme/shop-api")]
    static var saved: Deliverable {
        var d = Deliverable(project: "Shop", feature: "Saved carts", name: "Saved carts", promise: "Carts survive a restart")
        d.runsIn = .test("staging")
        return d
    }
    static var sheet: ProjectSheet {
        var s = ProjectSheet(name: "Shop", business: "shop")
        s.repos = [SheetRepo(folder: "/w/shop-api", github: "acme/shop-api", createRemote: false, baseBranch: "main", requireCi: true, needsRequiredCheck: false)]
        return s
    }
    static let detected = [DetectedRepo(folder: "/w/shop-api", github: "acme/shop-api", isGit: true)]
    static var draft: FeatureDraft {
        var d = FeatureDraft(id: "draft-1", project: "Shop", description: "Keep the cart", at: noon)
        d.deliverable = deliverable
        return d
    }

    /// Every prompt in Scope 2 of the card, by golden file name.
    static func prompts(_ l: OutputLanguage) -> [(name: String, text: String)] {
        [
            ("interviewer", interviewerPrompt(project: "Shop", description: "Keep the cart after a restart", attachments: ["https://example.com/spec"], repos: ["acme/shop-api"],
                                              history: "Gift cards: shipped", files: [file], budget: 5, language: l)),
            ("interviewer-stages", interviewerPrompt(project: "Shop", description: "Keep the cart", attachments: [], repos: [], history: "", stages: staged, language: l)),
            ("researcher", researcherPrompt(deliverable: deliverable, repos: ["acme/shop-api"], files: [file], language: l)),
            ("planner", plannerPrompt(project: "Shop", deliverable: deliverable, research: [ResearchNote(text: "Use Codable", source: "https://swift.org (2026-01-01)")],
                                      repos: ["acme/shop-api", "acme/shop-app"], existing: ["CF-12 [Shop] Cart badge"], history: past, files: [file], language: l)),
            ("planner-stages", plannerPrompt(project: "Shop", deliverable: { var d = deliverable; d.stages = staged; return d }(), research: [], repos: ["acme/shop-api"],
                                             existing: [], history: [], language: l)),
            ("refuter", refuterPrompt(plan: plan, deliverable: deliverable, files: [file], language: l)),
            ("project-interview", projectInterviewPrompt(sheet: sheet, detected: detected, language: l)),
            ("project-interview-turn", projectInterviewTurnPrompt(answer: "Yes, staging", sheet: sheet, asked: 1, language: l)),
            ("helper", helperPrompt(context, question: "Why is it blocked?", language: l)),
            ("brief", briefPrompt(context, facts: facts, options: ["Check again", "Skip"], language: l)),
            ("draft", draftPrompt(project: "Shop", feature: "Saved carts", cards: cards, language: l)),
            ("finish", finishPrompt(saved, cards: cards, comments: [TrelloComment(at: noon, text: "Shipped to staging")], language: l)),
            ("fix", fixPrompt(saved, problem: "The cart is empty after a restart", cards: cards, language: l)),
        ]
    }
}

/// The verbatim-labels list every pt-BR prompt carries, word for word as the card gives it.
private let labelsList = "Keep verbatim in English: JSON keys, `kind` values, the card contract labels (`Topic:`, `Type:`, `Repo:`, `Path:`, `Spec:`, `Depends on:`, `Needs access:`, `Base:`), the `##` section headings, `Locked test changes: none`, `[NEEDS CLARIFICATION: … — default: … — owner: …]`, size and type values."

private func fixture(_ path: String) throws -> String {
    try String(contentsOf: packageRoot.appendingPathComponent("Tests/CherryCoreTests/Fixtures/\(path)"), encoding: .utf8)
}

/// A JSON object written before `language` existed: the field is taken out of what the current type encodes.
private func withoutLanguage<T: Encodable>(_ value: T) throws -> Data {
    var o = try JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) as! [String: Any]
    o["language"] = nil
    return try JSONSerialization.data(withJSONObject: o)
}

// CF-227: the feature flow, Add project and the helpers write their values in pt-BR when the feature started in pt-BR,
// while every label the dispatcher and the plan checks read stays English.
@Suite struct PTBRPromptTests {
    @Test("CF-227 every listed prompt in English is byte-identical to its golden copy") func englishGoldens() throws {
        let prompts = PromptSamples.prompts(.en)
        #expect(prompts.count == 13)
        for p in prompts {
            let golden = try fixture("prompts-en/\(p.name).txt")
            #expect(p.text == golden, "\(p.name) changed in English")
        }
    }

    @Test("CF-227 the default language is English, so callers that pass none get the golden prompt") func defaultIsEnglish() throws {
        let s = PromptSamples.self
        #expect(researcherPrompt(deliverable: s.deliverable, repos: ["acme/shop-api"], files: [s.file]) == (try fixture("prompts-en/researcher.txt")))
        #expect(helperPrompt(s.context, question: "Why is it blocked?") == (try fixture("prompts-en/helper.txt")))
        #expect(projectInterviewPrompt(sheet: s.sheet, detected: s.detected) == (try fixture("prompts-en/project-interview.txt")))
    }

    @Test("CF-227 every listed prompt in pt-BR asks for Brazilian Portuguese and keeps the labels list") func ptBRBlock() {
        for p in PromptSamples.prompts(.ptBR) {
            #expect(p.text.contains("Brazilian Portuguese"), "\(p.name)")
            #expect(p.text.contains(labelsList), "\(p.name)")
            #expect(p.text.contains("The feature name on `Topic:` is the feature name as locked."), "\(p.name)")
            #expect(p.text.contains("card titles after the `[<project>] ` prefix"), "\(p.name)")
        }
        // No English-only line is left to pull the reply back to English.
        let byName = Dictionary(uniqueKeysWithValues: PromptSamples.prompts(.ptBR).map { ($0.name, $0.text) })
        #expect(byName["interviewer"]?.contains("Write in plain English") == false)
        #expect(byName["interviewer"]?.contains("Propose the feature name, in `started` and in `proposeLock`, in Brazilian Portuguese too.") == true)
        #expect(byName["planner"]?.contains("Follows the card contract below, with its labels and headings in English") == true)
        #expect(byName["helper"]?.contains("Answer in the language of the question") == false)
        #expect(byName["draft"]?.contains("the language the cards are written in") == false)
        #expect(byName["draft"]?.contains("`NAME:`") == true && byName["fix"]?.contains("`CARD:`") == true)
        // The helper's question stays the last thing it reads.
        #expect(byName["helper"]?.hasSuffix("=== The question ===\nWhy is it blocked?") == true)
    }

    @Test("CF-227 the pt-BR planner fixture parses, passes the plan checks and its cards still read") func ptBRPlannerFixture() throws {
        let deliverable = DeliverableDraft(feature: "Carrinhos salvos", name: "Carrinhos salvos", promise: "O carrinho sobrevive a um reinício",
                                           scenarios: [AcceptanceScenario(id: "S1", text: "Abro a loja, ponho um livro, reinicio e vejo o livro"),
                                                       AcceptanceScenario(id: "S2", text: "Abro o carrinho, esvazio, reinicio e vejo vazio")],
                                           runsIn: .production)
        guard case .success(.plan(let plan)) = parseFeatureReply(try fixture("ptbr/planner-reply.txt"), expecting: FeatureReplyKind.plan) else {
            Issue.record("the pt-BR plan did not parse: \(parseFeatureReply((try? fixture("ptbr/planner-reply.txt")) ?? "", expecting: FeatureReplyKind.plan))")
            return
        }
        #expect(plan.cards.count == 4)
        let problems = checkPlan(plan, deliverable: deliverable, project: "Loja", repos: ["acme/shop-api", "acme/shop-app"], existing: ["CF-12"])
        #expect(problems == [], "\(problems.map(\.message))")

        // As created: placeholders become real ids, the title keeps its untranslated prefix.
        let d2 = plan.cards[1]
        let desc = d2.desc.replacingOccurrences(of: "{{D1}}", with: "CF-301")
        #expect(topic(desc: desc, labels: []) == deliverable.feature)
        #expect(dependencies(desc) == ["CF-301", "CF-12"])
        #expect(repoLine(desc) == "acme/shop-app")
        #expect(parseTitle(d2.title + " · to do").project == "Loja")
        #expect(parseTitle(d2.title + " · to do").title == "Mostrar o carrinho salvo no app")
        #expect(dependencies(plan.cards[0].desc) == [])
    }

    @Test("CF-227 a pt-BR criterion approved by a named person blocks") func ptBRApprovedByNameBlocks() {
        for ac in ["Aprovado por Ana antes do merge", "O PR é aprovado por Bruno", "Assinado por Carla no fim"] {
            #expect(needsSergio(card(ac)).map(\.need) == [.namedApprover], "\(ac)")
        }
        let plan = FeaturePlan(cards: [CardDraft(ref: "D1", title: "[Loja] X", repo: "acme/shop-api", desc: "Topic: X\nRepo: acme/shop-api\nDepends on: none\n" + card("Aprovado por Ana antes do merge"))])
        let found = checkPlan(plan, deliverable: DeliverableDraft(feature: "X"), project: "Loja", repos: ["acme/shop-api"], existing: [])
            .filter { $0.message.contains("Aprovado por Ana antes do merge") }
        #expect(found.map(\.blocking) == [true])
        #expect(found.first?.message == "This acceptance criterion waits for a named person's approval; make it a test, log, PR state or diff: “Aprovado por Ana antes do merge”")
        // Sergio by name blocks in pt-BR as in English.
        #expect(needsSergio(card("O Sérgio aprova a cor")).map(\.need) == [.sergio])
    }

    @Test("CF-227 pt-BR manual checks and other people get the same warning as their English equivalents") func ptBRSameSplitAsEnglish() {
        let pairs = [("Manual QA passes", "QA manual passa"), ("Verify manually on a phone", "Validação manual num celular"),
                     ("Tested manually on iOS 18", "Testado manualmente no iOS 18"), ("Ana reviews the PR", "Ana revisa o PR"),
                     ("QA team confirms the flow", "A equipe de QA confirma o fluxo"), ("The PR is approved", "O PR é aprovado"),
                     ("Reviewed by Ana", "Revisado por Ana"), ("Ask Ana to check the copy", "Pedir para Ana conferir o texto"),
                     ("The designer signs off on the colours", "O designer assina as cores")]
        for (en, pt) in pairs {
            let english = needsSergio(card(en)).map(\.need), portuguese = needsSergio(card(pt)).map(\.need)
            #expect(english == [.maybe], "\(en)")
            #expect(portuguese == english, "\(pt)")
        }
        // Checks that need nobody stay clean in pt-BR too.
        for ac in ["`swift test` passa", "O log mostra `carrinho salvo`", "O teste confirma que o carrinho volta", "A lista de aprovações é ordenada", "PR merged"] {
            #expect(needsSergio(card(ac)).isEmpty, "\(ac)")
        }
    }

    @Test("CF-227 an old FeatureDraft and an old Deliverable decode with no language and get English prompts") func oldDataIsEnglish() throws {
        let draft = try JSONDecoder().decode(FeatureDraft.self, from: try withoutLanguage(PromptSamples.draft))
        #expect(draft.language == nil && draft.outputLanguage == .en)
        let saved = try JSONDecoder().decode(Deliverable.self, from: try withoutLanguage(PromptSamples.saved))
        #expect(saved.language == nil && saved.outputLanguage == .en)
        #expect(fixPrompt(saved, problem: "The cart is empty after a restart", cards: PromptSamples.cards, language: saved.outputLanguage) == (try fixture("prompts-en/fix.txt")))
        #expect(researcherPrompt(deliverable: PromptSamples.deliverable, repos: ["acme/shop-api"], files: [PromptSamples.file], language: draft.outputLanguage)
                == (try fixture("prompts-en/researcher.txt")))
        let project = try JSONDecoder().decode(ProjectDraft.self, from: try withoutLanguage(ProjectDraft(id: "p", folders: ["/w"], created: noon)))
        #expect(project.language == nil)
    }

    @Test("CF-227 locking a pt-BR draft gives a pt-BR deliverable that keeps its language and plans in pt-BR") func lockKeepsLanguage() throws {
        // The test process shows English.
        #expect(OutputLanguage.app == .en)
        var d = FeatureDraft(id: "draft-2", project: "Loja", description: "Guardar o carrinho", at: noon, language: .ptBR)
        d.deliverable = PromptSamples.deliverable
        d.lock(now: noon)
        let again = try JSONDecoder().decode(FeatureDraft.self, from: try JSONEncoder().encode(d))
        #expect(again.language == .ptBR)

        for made in [Deliverable(draft: again.deliverable, project: again.project, rollout: "CF-9", estimate: nil, at: noon, language: again.language),
                     Deliverable(draft: again.deliverable, project: again.project, rollout: nil, estimate: nil, at: noon, stageCards: [:], settings: nil, language: again.language)] {
            #expect(made.language == .ptBR)
            let kept = try JSONDecoder().decode(Deliverable.self, from: try JSONEncoder().encode(made))
            #expect(kept.language == .ptBR)
            let planner = plannerPrompt(project: kept.project, deliverable: again.deliverable, research: [], repos: ["acme/shop-api"], existing: [], history: [], language: kept.outputLanguage)
            #expect(planner.contains("Write every free-text value in Brazilian Portuguese"))
            #expect(fixPrompt(kept, problem: "O carrinho some", cards: PromptSamples.cards, language: kept.outputLanguage).contains("Brazilian Portuguese"))
        }
        // Without a language the deliverable stays English, as before.
        #expect(Deliverable(draft: again.deliverable, project: "Loja", rollout: nil, estimate: nil, at: noon).language == nil)
    }

    /// An `## Acceptance criteria` section with one line.
    private func card(_ ac: String) -> String { "## Acceptance criteria\n- \(ac)\n\n## Verify\n- `swift test`" }
}
