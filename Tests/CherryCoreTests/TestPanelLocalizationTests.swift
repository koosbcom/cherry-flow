import Foundation
import Testing
@testable import CherryCore

// Regression tests for PT-BR localization of the merged step 11-13 test panel and shipped flows (CF-252).

@Suite struct TestPanelLocalizationTests {
    private static let noon = Date(timeIntervalSince1970: 1_780_000_000)

    @Test("F2: shownResetBecause localizes both reset explanations, including saved runs, preserving commit IDs")
    func resetBecauseLocalized() throws {
        let pt = try catalogHook("pt-BR")
        let first = "The agent posted its commits (shop@abc1234) after you started. Your earlier results were for an earlier note."
        let next = "The agent posted new commits (shop@abc1234 → shop@def5678). Your earlier results were for the old ones."

        // English stays byte for byte as stored.
        #expect(shownResetBecause(first) == first)
        #expect(shownResetBecause(next) == next)

        // PT-BR translates both saved explanations and keeps the commit IDs intact.
        let ptFirst = withCoreText(pt) { shownResetBecause(first) }
        let ptNext = withCoreText(pt) { shownResetBecause(next) }
        #expect(ptFirst != first && ptFirst.contains("shop@abc1234") && !ptFirst.contains("The agent"))
        #expect(ptNext != next && ptNext.contains("shop@abc1234 → shop@def5678") && !ptNext.contains("The agent"))
    }

    @Test("F3: stepParts localizes singular and plural command phrases while preserving commands and surrounding text")
    func stepPartsLocalized() throws {
        let pt = try catalogHook("pt-BR")
        let single = "Execute `swift test` no Terminal."
        let multi = "Opcional: `/tmp/a.sh`, depois `swift test --filter L10n`."

        let enSingle = stepParts(single)
        #expect(enSingle.words == "Execute run the command below no Terminal.")
        #expect(enSingle.commands == ["swift test"])

        let ptSingle = withCoreText(pt) { stepParts(single) }
        #expect(ptSingle.commands == ["swift test"])
        #expect(ptSingle.words == "Execute rode o comando abaixo no Terminal.")

        let ptMulti = withCoreText(pt) { stepParts(multi) }
        #expect(ptMulti.commands == ["/tmp/a.sh", "swift test --filter L10n"])
        #expect(ptMulti.words == "Opcional: rode os comandos abaixo.")

        // Command-only step still drops words in PT-BR.
        let ptOnly = withCoreText(pt) { stepParts("`bash scripts/start.sh`") }
        #expect(ptOnly.words.isEmpty && ptOnly.commands == ["bash scripts/start.sh"])
    }

    @Test("F4: acceptedText and OpenNote.pinsLine localize all states in PT-BR while preserving pins and configured env names")
    func shippedLocalized() throws {
        let pt = try catalogHook("pt-BR")
        let prodSettings = ProjectSettings(stages: [.local, .prod], prodName: "production")
        let liveSettings = ProjectSettings(stages: [.local, .prod], prodName: "live")
        let scenarios = [AcceptanceScenario(id: "S1", text: "Abre a loja")]

        func makeBook(_ settings: ProjectSettings) -> DeliverableBook {
            var choices = defaultStageChoices(settings)
            choices[1] = StageChoice(kind: .dev, on: false, reason: "not chosen")
            let draft = DeliverableDraft(feature: "Loja", name: "Loja", promise: "Funciona", scenarios: scenarios, steps: "Abra", stages: choices)
            let d = Deliverable(draft: draft, project: "Loja", rollout: nil, estimate: nil, at: Self.noon, stageCards: [.local: "CF-14", .prod: "CF-16"], settings: settings, language: .ptBR)
            var b = DeliverableBook(); _ = b.save(d, board: [], dispatcher: DispatcherData()); return b
        }
        func board(_ stages: [String: CardStage]) -> [FeatureCard] {
            stages.sorted { $0.key < $1.key }.map { id, s in
                FeatureCard(id: id, project: "Loja", feature: "Loja", seen: SeenCard(title: id, shortLink: id, stage: s, started: s != .resting))
            }
        }
        let disp = DispatcherData(cards: ["CF-16": CardState(shortLink: "CF-16", phase: .asking, resumeTo: "stage")])

        // Approved with pins (default production -> produção)
        var withPins = makeBook(prodSettings)
        _ = withPins.look(board(["CF-14": .done, "CF-16": .needsYou]), dispatcher: disp)
        withPins.approveStage(withPins.deliverables[0].id, pins: ["acme/shop@abcdef1234567"], link: nil, now: Self.noon, note: "Builder | Link: x\nPinned: acme/shop@abcdef1234567")
        let dPins = withPins.deliverables[0]
        #expect(withCoreText(pt) { acceptedText(dPins) } == "produção em shop@abcdef1")
        #expect(withCoreText(pt) { dPins.howToOpen[0].pinsLine } == "Roda shop@abcdef1")

        // Configured env name ("live") is preserved
        var withLive = makeBook(liveSettings)
        _ = withLive.look(board(["CF-14": .done, "CF-16": .needsYou]), dispatcher: disp)
        withLive.approveStage(withLive.deliverables[0].id, pins: ["acme/shop@abcdef1234567"], link: nil, now: Self.noon, note: "Builder | Link: x")
        #expect(withCoreText(pt) { acceptedText(withLive.deliverables[0]) } == "live em shop@abcdef1")

        // Approved on card (no pins recorded)
        var onCard = makeBook(prodSettings)
        _ = onCard.look(board(["CF-14": .done, "CF-16": .done]), dispatcher: DispatcherData())
        onCard.keepNote(onCard.deliverables[0].id, card: "CF-16", text: "Builder | Link: x")
        let dCard = onCard.deliverables[0]
        let ptCardSummary = withCoreText(pt) { acceptedText(dCard) }
        let ptCardPins = withCoreText(pt) { dCard.howToOpen[0].pinsLine }
        #expect(ptCardSummary == "produção com commits fixados não registrados (aprovada no cartão)")
        #expect(ptCardPins == "Commits fixados não registrados: aprovada no cartão")

        // Not approved on card, no pins
        let plainOpen = OpenNote(stage: Stage(kind: .prod, environment: "production", decided: .approved), note: StageNote(), approvedOnCard: false)
        #expect(withCoreText(pt) { plainOpen.pinsLine } == "Commits fixados não registrados")
        var noPins = dPins
        noPins.stages[2].pins = []
        #expect(withCoreText(pt) { acceptedText(noPins) } == "produção com commits fixados não registrados")
    }

    @Test("F5: shownTestWordingProblem localizes parser diagnostics while preserving English retry instructions")
    func testWordingDiagnosticLocalized() throws {
        let pt = try catalogHook("pt-BR")
        let bad = parseTestWording("No markers at all.", scenarios: ["S1"], key: "k")
        #expect(!bad.problems.isEmpty)
        // Retry instructions sent to helper stay English.
        let retry = testWordingFixRequest(bad.problems)
        #expect(retry.contains("Your last reply could not be shown as it is:"))
        #expect(retry.contains("the reply could not be read"))

        // User-facing diagnostic is localized in PT-BR.
        let ptMissingMarkers = withCoreText(pt) { shownTestWordingProblem(bad.problems.first) }
        #expect(ptMissingMarkers == "não foi possível ler a resposta dele")

        let missingS2 = parseTestWording("=== REPLY ===\n{\"needs\": [], \"lookFor\": {\"S1\": \"Cart shows item\"}}\n=== END ===", scenarios: ["S1", "S2"], key: "k")
        let ptMissingS2 = withCoreText(pt) { shownTestWordingProblem(missingS2.problems.first) }
        #expect(ptMissingS2.contains("S2") && !ptMissingS2.contains("missing"))

        let withLink = parseTestWording("=== REPLY ===\n{\"needs\": [], \"lookFor\": {\"S1\": \"Open https://example.com\"}}\n=== END ===", scenarios: ["S1"], key: "k")
        let ptLink = withCoreText(pt) { shownTestWordingProblem(withLink.problems.first) }
        #expect(ptLink == "uma das linhas incluía um endereço web")

        #expect(withCoreText(pt) { shownTestWordingProblem(nil) } == "ele não retornou nenhum")
    }

    @Test("F6: failureReport and resultsLine follow the deliverable language while preserving IDs, pins and user text")
    func reportAndResultsFollowDeliverableLanguage() throws {
        let pt = try catalogHook("pt-BR")
        let scenarios = [
            AcceptanceScenario(id: "S1", text: "Adiciono um item e recarrego."),
            AcceptanceScenario(id: "S2", text: "Abro no iPad."),
            AcceptanceScenario(id: "S3", text: "Troco de conta."),
        ]
        var dPT = Deliverable(project: "Loja", feature: "Carrinho", name: "Carrinho", steps: "Abrir a loja", rollout: "CF-3")
        dPT.language = .ptBR
        dPT.scenarios = scenarios
        dPT.stages = [Stage(kind: .dev, environment: "staging", card: "CF-10", round: 2)]
        let plan = TestPlan(phase: .testing, stage: .dev, stageName: "staging", round: 2,
                            steps: ["Abrir o carrinho", "Adicionar item"],
                            items: [
                                TestPlan.Item(id: "S1", text: scenarios[0].text, tryText: "adicione e recarregue", expect: "item continua lá"),
                                TestPlan.Item(id: "S2", text: scenarios[1].text),
                                TestPlan.Item(id: "S3", text: scenarios[2].text),
                            ],
                            pins: ["acme/shop@abc1234aaaa"])
        let run = TestRun(stage: .dev, round: 2, pins: ["acme/shop@abc1234aaaa"], checks: [
            ScenarioCheck(scenario: "S1", result: .doesntWork, saw: "Ficou vazio", screenshots: ["/shots/s1.png"]),
            ScenarioCheck(scenario: "S2", result: .works),
            ScenarioCheck(scenario: "S3", result: .couldntTry, saw: "Sem segunda conta"),
        ], approvedWithout: "Testo depois")

        let ptReport = inFeatureLanguage(dPT.outputLanguage, translations: pt) { failureReport(dPT, run: run, plan: plan) }
        #expect(ptReport.contains("1 de 3 cenários não funcionam em staging (rodada 2), testando shop@abc1234."))
        #expect(ptReport.contains("S1: Adiciono um item e recarrego."))
        #expect(ptReport.contains("Passos informados: 1. Abrir o carrinho 2. Adicionar item"))
        #expect(ptReport.contains("Teste: adicione e recarregue"))
        #expect(ptReport.contains("Esperado: item continua lá"))
        #expect(ptReport.contains("Sergio viu: Ficou vazio"))
        #expect(ptReport.contains("Capturas de tela: /shots/s1.png"))
        #expect(ptReport.contains("Funciona: S2. Não testados: S3 (não deu para testar: Sem segunda conta)."))

        let ptLine = inFeatureLanguage(dPT.outputLanguage, translations: pt) { resultsLine(run, plan: plan) }
        #expect(ptLine == "S1 não funciona (Ficou vazio), S2 funciona, S3 não deu para testar (Sem segunda conta). Aprovada sem S3: Testo depois.")

        // Dispatcher reject prefix stays English even around a PT-BR report.
        #expect(stageRejectAnswer(ptReport).hasPrefix("reject: 1 de 3 cenários"))

        // An English deliverable stays English even when a PT-BR app hook is active.
        var dEN = dPT
        dEN.language = .en
        let enReport = withCoreText(pt) { inFeatureLanguage(dEN.outputLanguage, translations: pt) { failureReport(dEN, run: run, plan: plan) } }
        let enLine = withCoreText(pt) { inFeatureLanguage(dEN.outputLanguage, translations: pt) { resultsLine(run, plan: plan) } }
        #expect(enReport.contains("1 of 3 scenarios don't work on staging (round 2), testing shop@abc1234."))
        #expect(enReport.contains("Works: S2. Not tried: S3 (couldn't try: Sem segunda conta)."))
        #expect(enLine.contains("S1 doesn't work (Ficou vazio), S2 works, S3 couldn't try (Sem segunda conta). Approved without S3: Testo depois."))
    }
}
