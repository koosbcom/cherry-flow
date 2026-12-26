import Foundation

/// Canned helper replies, so the New feature flow can be tried on the sample board without T3 (R76.f).
/// The first plan leaves one scenario out of the end-to-end card, so the check has something to change.
/// Replies follow `draft.outputLanguage`, so a feature keeps the language it started in even after an app language switch.
public enum SampleFeature {
    public static let feature = "Saved carts"

    public static func featureName(for language: OutputLanguage) -> String {
        switch language {
        case .en: "Saved carts"
        case .ptBR: "Carrinhos salvos"
        }
    }

    private static func questions(for language: OutputLanguage) -> [FeatureQuestion] {
        switch language {
        case .en:
            return [
                FeatureQuestion(id: "q1", text: "What does a saved cart promise?", why: "Every card is checked against this one sentence.", checked: "Read the cart code: carts live only in the browser today.", field: .promise,
                                recommended: .init(label: "Pick up the cart on any device", detail: "Signed-in shoppers find their cart where they left it"),
                                alternatives: [.init(label: "Keep the cart after closing the browser", detail: "Same device only"), .init(label: "Share a cart with a link", detail: "Someone else can open it")]),
                FeatureQuestion(id: "q2", text: "Which of these must work before you accept it?", why: "Each one becomes an end-to-end test.", field: .scenarios,
                                recommended: .init(label: "I add a product on my phone, open the shop on my laptop, I see it in the cart"),
                                alternatives: [.init(label: "I sign out and back in, I see the same cart"), .init(label: "A cart untouched for 30 days is empty when I come back")], multiSelect: true),
                FeatureQuestion(id: "q3", text: "Where should it run when it is done?", why: "The rollout card goes there.", checked: "config.json lists a staging environment for acme/storefront.", field: .runsIn,
                                recommended: .init(label: "Production", detail: "Shoppers get it"), alternatives: [.init(label: "Staging", detail: "Only you try it first")]),
                FeatureQuestion(id: "q4", text: "What is out of scope?", why: "So no card grows into it.", field: .outOfScope,
                                recommended: .init(label: "Carts of guests who never sign in"), alternatives: [.init(label: "Merging two carts"), .init(label: "Nothing")], multiSelect: true),
            ]
        case .ptBR:
            return [
                FeatureQuestion(id: "q1", text: "O que um carrinho salvo promete?", why: "Todo cartão é checado contra esta frase.", checked: "Li o código do carrinho: hoje os carrinhos vivem só no navegador.", field: .promise,
                                recommended: .init(label: "Retomar o carrinho em qualquer aparelho", detail: "Quem entra na conta encontra o carrinho de onde parou"),
                                alternatives: [.init(label: "Manter o carrinho depois de fechar o navegador", detail: "Só no mesmo aparelho"), .init(label: "Compartilhar um carrinho por link", detail: "Outra pessoa pode abrir")]),
                FeatureQuestion(id: "q2", text: "Quais destes cenários precisam funcionar antes de você aceitar?", why: "Cada um vira um teste de ponta a ponta.", field: .scenarios,
                                recommended: .init(label: "Adiciono um produto no celular, abro a loja no computador e vejo no carrinho"),
                                alternatives: [.init(label: "Saio da conta e entro de novo, e vejo o mesmo carrinho"), .init(label: "Um carrinho sem uso por 30 dias aparece vazio quando volto")], multiSelect: true),
                // "Production" and "Staging" stay in English because Cherry Flow reads runsIn option labels verbatim.
                FeatureQuestion(id: "q3", text: "Onde isso deve rodar quando estiver pronto?", why: "O cartão de lançamento vai para lá.", checked: "config.json lista um ambiente de staging para acme/storefront.", field: .runsIn,
                                recommended: .init(label: "Production", detail: "Clientes recebem a novidade"), alternatives: [.init(label: "Staging", detail: "Só você testa primeiro")]),
                FeatureQuestion(id: "q4", text: "O que fica fora do escopo?", why: "Para nenhum cartão crescer para esse lado.", field: .outOfScope,
                                recommended: .init(label: "Carrinhos de visitantes que nunca entram na conta"), alternatives: [.init(label: "Juntar dois carrinhos"), .init(label: "Nada")], multiSelect: true),
            ]
        }
    }

    private static func researchNotes(for language: OutputLanguage) -> [ResearchNote] {
        switch language {
        case .en:
            return [
                ResearchNote(text: "Keep the cart on the server keyed by the account, and merge the guest cart in at sign-in.", source: "web.dev, 2026-10"),
                ResearchNote(text: "Expire carts on a schedule rather than on read, or old carts reappear for a moment.", source: "Shopify engineering blog, 2026-06"),
                ResearchNote(text: "Whether prices in a saved cart update to today's: unconfirmed, ask the shop owner."),
            ]
        case .ptBR:
            return [
                ResearchNote(text: "Guardar o carrinho no servidor associado à conta e mesclar o carrinho de visitante ao entrar.", source: "web.dev, 2026-10"),
                ResearchNote(text: "Expirar carrinhos em uma tarefa agendada em vez de na leitura, senão carrinhos antigos reaparecem por um instante.", source: "Shopify engineering blog, 2026-06"),
                ResearchNote(text: "Se os preços de um carrinho salvo atualizam para os de hoje: não confirmado, perguntar a quem administra a loja."),
            ]
        }
    }

    private static func refuterProblem(for scenario: String, language: OutputLanguage) -> String {
        switch language {
        case .en: "\(scenario) is not turned into an end-to-end test"
        case .ptBR: "\(scenario) não virou um teste de ponta a ponta"
        }
    }

    public static func reply(_ role: FeatureRole, draft: FeatureDraft, expecting: Set<String>, reopened: DeliverableField?, repo: String) -> FeatureReply {
        let language = draft.outputLanguage
        switch role {
        case .interviewer:
            if expecting.contains("started") { return .started(feature: featureName(for: language), size: .small) }
            let qs = questions(for: language)
            // CF-479: at his question limit the sample proposes the lock, with the questions it did not get to as open points.
            if !expecting.contains("question") {
                let answered = Set(draft.answers.map { $0.question.components(separatedBy: "-").first ?? $0.question })
                var d = deliverable(draft, language: language)
                let open = qs.filter { !answered.contains($0.id) }.map { "[NEEDS CLARIFICATION: \($0.text) — default: \($0.recommended.label) — owner: Sergio]" }
                d.needsClarification = open.isEmpty ? nil : open
                return .proposeLock(d)
            }
            if let field = reopened, var q = qs.first(where: { $0.field == field }) { q.id += "-again\(draft.revision)"; return .question(q) }
            let answered = Set(draft.answers.map { $0.question.components(separatedBy: "-").first ?? $0.question })
            if let q = qs.first(where: { !answered.contains($0.id) }) { return .question(q) }
            return .proposeLock(deliverable(draft, language: language))
        case .researcher:
            return .research(researchNotes(for: language))
        case .planner:
            return .plan(plan(draft, repo: repo, fixed: !(draft.plan?.cards.isEmpty ?? true), language: language))
        case .refuter:
            let all = Set((draft.deliverable.scenarios.isEmpty ? deliverable(draft, language: language).scenarios : draft.deliverable.scenarios).map(\.id))
            let e2e = draft.plan?.cards.first(where: \.isEndToEnd)
            let missing = all.subtracting(e2e?.scenarios ?? []).sorted()
            return .verdict(missing.isEmpty ? RefuterVerdict(passed: true, findings: [])
                            : RefuterVerdict(passed: false, findings: missing.map { .init(card: e2e?.ref, problem: refuterProblem(for: $0, language: language)) }))
        }
    }

    /// The files a sample helper "could not open": Pages, Numbers and Keynote files, which its tools can't read either.
    public static func couldNotRead(_ files: [FeatureFile]) -> [String] {
        files.filter { ["pages", "numbers", "key"].contains(URL(fileURLWithPath: $0.name).pathExtension.lowercased()) }.map(\.path)
    }

    private static func deliverable(_ draft: FeatureDraft, language: OutputLanguage) -> DeliverableDraft {
        let fallback = featureName(for: language)
        let topic = draft.deliverable.feature.isEmpty ? fallback : draft.deliverable.feature
        switch language {
        case .en:
            return DeliverableDraft(feature: topic, name: "Saved carts", promise: "Pick up the cart on any device",
                                    scenarios: [AcceptanceScenario(id: "S1", text: "I add a product on my phone, open the shop on my laptop, I see it in the cart"),
                                                AcceptanceScenario(id: "S2", text: "I sign out and back in, I see the same cart"),
                                                AcceptanceScenario(id: "S3", text: "A cart untouched for 30 days is empty when I come back")],
                                    runsIn: .production, outOfScope: ["Carts of guests who never sign in"])
        case .ptBR:
            return DeliverableDraft(feature: topic, name: "Carrinhos salvos", promise: "Retomar o carrinho em qualquer aparelho",
                                    scenarios: [AcceptanceScenario(id: "S1", text: "Adiciono um produto no celular, abro a loja no computador e vejo no carrinho"),
                                                AcceptanceScenario(id: "S2", text: "Saio da conta e entro de novo, e vejo o mesmo carrinho"),
                                                AcceptanceScenario(id: "S3", text: "Um carrinho sem uso por 30 dias aparece vazio quando volto")],
                                    runsIn: .production, outOfScope: ["Carrinhos de visitantes que nunca entram na conta"])
        }
    }

    private static func cardCopy(for language: OutputLanguage) -> [(title: String, acs: [String])] {
        switch language {
        case .en:
            return [
                ("Keep the cart on the server", ["A unit test saves and reads a cart by account", "The migration adds the carts table"]),
                ("Load the saved cart at sign-in", ["A test signs in on a second session and finds the cart"]),
                ("Empty carts untouched for 30 days", ["A test with a clock 31 days ahead finds the cart empty"]),
                ("End-to-end tests for saved carts", ["Every scenario of the deliverable is an end-to-end test that passes in CI"]),
                ("Saved carts in production", ["The deploy log shows the release", "The carts table exists in production"]),
            ]
        case .ptBR:
            return [
                ("Guardar o carrinho no servidor", ["Um teste unitário salva e lê um carrinho por conta", "A migração adiciona a tabela de carrinhos"]),
                ("Carregar o carrinho salvo ao entrar na conta", ["Um teste entra em uma segunda sessão e encontra o carrinho"]),
                ("Esvaziar carrinhos sem uso por 30 dias", ["Um teste com o relógio 31 dias à frente encontra o carrinho vazio"]),
                ("Testes de ponta a ponta para carrinhos salvos", ["Cada cenário da entrega vira um teste de ponta a ponta que passa no CI"]),
                ("Carrinhos salvos em produção", ["O log do deploy mostra a nova versão", "A tabela de carrinhos existe em produção"]),
            ]
        }
    }

    private static func contextLine(for file: FeatureFile, language: OutputLanguage) -> String {
        switch language {
        case .en: "- From \(file.name) (attached): the parts about saved carts, in short."
        case .ptBR: "- De \(file.name) (anexado): os trechos sobre carrinhos salvos, em resumo."
        }
    }

    private static func plan(_ draft: FeatureDraft, repo: String, fixed: Bool, language: OutputLanguage) -> FeaturePlan {
        let p = draft.project, topic = draft.deliverable.feature.isEmpty ? featureName(for: language) : draft.deliverable.feature
        // Attached documents are named and summarised, never given by path: the builders can't open the copies.
        let readable = draft.files.filter { f in !couldNotRead([f]).contains(f.path) }
        let context = readable.isEmpty ? "" : "## Context\n" + readable.map { contextLine(for: $0, language: language) }.joined(separator: "\n") + "\n\n"
        let copy = cardCopy(for: language)
        func card(_ n: Int, deps: [Int], scenarios: [String], e2e: Bool = false, rollout: Bool = false, size: FeatureSize = .medium) -> CardDraft {
            let (title, acs) = copy[n - 1]
            let depends = deps.isEmpty ? "none" : deps.map { "D\($0) {{D\($0)}}" }.joined(separator: ", ")
            let desc = "Topic: \(topic)\nRepo: \(repo)\nType: feature\nDepends on: \(depends)\n\n## Goal\n\(title).\n\n" + context
                + "## Acceptance criteria\n" + acs.map { "- \($0)" }.joined(separator: "\n")
            return CardDraft(ref: "D\(n)", title: "[\(p)] \(title)", repo: repo, desc: desc, dependsOn: deps.map { "D\($0)" }, scenarios: scenarios, isEndToEnd: e2e, isRollout: rollout, size: size, lookAlikes: ["SMPL0140", "SMPL0147"])
        }
        // The draft's own scenario ids. Every one is served by a card before the end-to-end card; the first plan leaves the last one off
        // the end-to-end card, so the check finds it and the fixed plan shows what the check changed.
        let ids = (draft.deliverable.scenarios.isEmpty ? deliverable(draft, language: language).scenarios : draft.deliverable.scenarios).map(\.id)
        let early = ids.count > 1 ? Array(ids.dropLast()) : ids, late = ids.last.map { [$0] } ?? []
        var cards = [
            card(1, deps: [], scenarios: early),
            card(2, deps: [1], scenarios: early, size: .small),
            card(3, deps: [1], scenarios: late, size: .small),
            card(4, deps: [1, 2, 3], scenarios: fixed ? ids : Array(ids.dropLast()), e2e: true),
            card(5, deps: [4], scenarios: [], rollout: true, size: .small),
        ]
        // With stages on, Cherry Flow adds the stage cards itself and a rollout card blocks Create, as the planner prompt says.
        if draft.deliverable.stages?.contains(where: \.on) == true { cards.removeAll(where: \.isRollout) }
        return FeaturePlan(cards: cards, research: [], checkChanges: [], userFlow: userFlow(language))
    }

    /// An invented user flow for the sample plan, so `--sample` shows the diagram: five steps, one gateway.
    private static func userFlow(_ language: OutputLanguage) -> UserFlow {
        let text: [(String, String)] = switch language {
        case .en: [("Adds a shoe on the phone", "I add a shoe to the cart on my phone."),
                   ("Opens the shop on the laptop", "Later I open the shop on my laptop."),
                   ("Signed in?", "The shop checks whether I am signed in."),
                   ("Signs in", "I sign in with the same account."),
                   ("Sees the saved cart", "The shoe is in the cart, where I left it."),
                   ("yes", ""), ("no", "")]
        case .ptBR: [("Adiciona um tênis no celular", "Adiciono um tênis ao carrinho no celular."),
                     ("Abre a loja no computador", "Depois abro a loja no computador."),
                     ("Entrou na conta?", "A loja vê se entrei na conta."),
                     ("Entra na conta", "Entro com a mesma conta."),
                     ("Vê o carrinho salvo", "O tênis está no carrinho, onde deixei."),
                     ("sim", ""), ("não", "")]
        }
        let kinds: [UserFlow.Node.Kind] = [.start, .task, .gateway, .task, .end]
        let nodes = (0..<5).map { UserFlow.Node(id: "n\($0 + 1)", kind: kinds[$0], label: text[$0].0, detail: text[$0].1) }
        return UserFlow(nodes: nodes, edges: [.init(from: "n1", to: "n2"), .init(from: "n2", to: "n3"), .init(from: "n3", to: "n5", label: text[5].0),
                                              .init(from: "n3", to: "n4", label: text[6].0), .init(from: "n4", to: "n5")])
    }
}

extension SampleFeature {
    /// A planned feature with `cards` cards, ready for Create on the sample board: build cards in waves of four, then the
    /// end-to-end card, then the rollout. For `--fly-probe` (CF-335), which times the Create sequence on a big feature.
    public static func manyCards(_ cards: Int, project: String, repo: String, at: Date) -> FeatureDraft {
        var draft = FeatureDraft(id: "fly-probe", project: project, description: "Saved carts across devices", at: at, language: .en)
        draft.deliverable = deliverable(draft, language: .en)
        let topic = draft.deliverable.feature, ids = draft.deliverable.scenarios.map(\.id)
        let builders = max(cards, 3) - 2
        func card(_ n: Int, deps: [Int], scenarios: [String], e2e: Bool = false, rollout: Bool = false) -> CardDraft {
            let title = e2e ? "End-to-end tests for saved carts" : rollout ? "Saved carts in production" : "Saved carts, part \(n)"
            let depends = deps.isEmpty ? "none" : deps.map { "D\($0) {{D\($0)}}" }.joined(separator: ", ")
            let desc = "Topic: \(topic)\nRepo: \(repo)\nType: feature\nDepends on: \(depends)\n\n## Goal\n\(title).\n\n"
                + "## Acceptance criteria\n- A unit test covers part \(n)"
            return CardDraft(ref: "D\(n)", title: "[\(project)] \(title)", repo: repo, desc: desc, dependsOn: deps.map { "D\($0)" },
                             scenarios: scenarios, isEndToEnd: e2e, isRollout: rollout, size: .small)
        }
        var plan: [CardDraft] = (1...builders).map { n in card(n, deps: n > 4 ? [n - 4] : [], scenarios: ids) }
        plan.append(card(builders + 1, deps: Array(1...builders), scenarios: ids, e2e: true))
        plan.append(card(builders + 2, deps: [builders + 1], scenarios: [], rollout: true))
        draft.plan = FeaturePlan(cards: plan)
        draft.locked = true
        draft.phase = .review
        return draft
    }
}
