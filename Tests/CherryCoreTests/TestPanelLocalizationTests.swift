import Foundation
import Testing
@testable import CherryCore

// Regression tests for PT-BR localization of the merged step 11-13 test panel and shipped flows (CF-252).

@Suite struct TestPanelLocalizationTests {
    private static let noon = Date(timeIntervalSince1970: 1_780_000_000)

    @Test("F1: defaultStageName distinguishes generated defaults from explicitly configured environment names")
    func defaultStageNameFlag() throws {
        let pt = try catalogHook("pt-BR")
        let scenarios = [AcceptanceScenario(id: "S1", text: "Abre a loja")]
        func deliverable(_ settings: ProjectSettings) -> Deliverable {
            var choices = defaultStageChoices(settings)
            choices[1] = StageChoice(kind: .dev, on: false, reason: "not chosen")
            let draft = DeliverableDraft(feature: "Loja", name: "Loja", promise: "Funciona", scenarios: scenarios, steps: "Abra", stages: choices)
            return Deliverable(draft: draft, project: "Loja", rollout: nil, estimate: nil, at: Self.noon, stageCards: [.local: "CF-14", .prod: "CF-16"], settings: settings, language: .ptBR)
        }
        func board(_ stages: [String: CardStage]) -> [FeatureCard] {
            stages.sorted { $0.key < $1.key }.map { id, s in
                FeatureCard(id: id, project: "Loja", feature: "Loja", seen: SeenCard(title: id, shortLink: id, stage: s, started: s != .resting))
            }
        }
        let prodWaiting = board(["CF-14": .done, "CF-16": .needsYou])

        // Generated default prod (prodName == nil): defaultStageName is true
        var defaultBook = DeliverableBook()
        _ = defaultBook.save(deliverable(ProjectSettings(stages: [.local, .prod])), board: prodWaiting, dispatcher: DispatcherData())
        #expect(defaultBook.deliverables[0].stages.last?.defaultEnvironment == true)
        let defaultPlan = testPlan(defaultBook.deliverables[0], note: nil)
        #expect(defaultPlan.stage == .prod && defaultPlan.stageName == "production" && defaultPlan.defaultStageName == true)

        // Explicitly configured environment named "production": defaultStageName is false (stays as entered)
        var configuredBook = DeliverableBook()
        _ = configuredBook.save(deliverable(ProjectSettings(stages: [.local, .prod], prodName: "production")), board: prodWaiting, dispatcher: DispatcherData())
        #expect(configuredBook.deliverables[0].stages.last?.defaultEnvironment == false)
        // Saved as configured, so it stays "production" even without the project's settings.
        let configuredPlan = testPlan(configuredBook.deliverables[0], note: nil)
        #expect(configuredPlan.stage == .prod && configuredPlan.stageName == "production" && configuredPlan.defaultStageName == false)

        // Failure report respects defaultStageName: generated default -> produção, configured "production" -> production
        let run = TestRun(stage: .prod, round: 1, checks: [ScenarioCheck(scenario: "S1", result: .doesntWork, saw: "Erro")])
        let ptDefaultReport = withCoreText(pt) { failureReport(defaultBook.deliverables[0], run: run, plan: defaultPlan) }
        let ptConfiguredReport = withCoreText(pt) { failureReport(configuredBook.deliverables[0], run: run, plan: configuredPlan) }
        #expect(ptDefaultReport.contains("em produção (rodada 1)"))
        #expect(ptConfiguredReport.contains("em production (rodada 1)"))

        // Restarting stages keeps defaultEnvironment intact
        defaultBook.restartStages(defaultBook.deliverables[0].id, cards: [.local: "CF-24", .prod: "CF-26"])
        configuredBook.restartStages(configuredBook.deliverables[0].id, cards: [.local: "CF-34", .prod: "CF-36"])
        #expect(defaultBook.deliverables[0].stages.last?.defaultEnvironment == true)
        #expect(configuredBook.deliverables[0].stages.last?.defaultEnvironment == false)

        // Unstaged deliverable: default production -> true; explicit test env named "production" -> false
        var unstagedDefault = Deliverable(project: "Loja", feature: "F", name: "F", rollout: "CF-1")
        unstagedDefault.scenarios = scenarios
        #expect(testPlan(unstagedDefault, note: nil).defaultStageName == true)
        var unstagedConfigured = unstagedDefault
        unstagedConfigured.runsIn = .test("production")
        #expect(testPlan(unstagedConfigured, note: nil).defaultStageName == false)
    }

    @Test("F1: a stage saved before defaultEnvironment existed reads its name against the project's settings")
    func legacyStageName() throws {
        let pt = try catalogHook("pt-BR")
        let legacy = Stage(kind: .prod, environment: "production")
        #expect(legacy.defaultEnvironment == nil)
        #expect(legacy.usesDefaultEnvironment && legacy.usesDefaultEnvironment(settings: nil))
        #expect(legacy.usesDefaultEnvironment(settings: ProjectSettings(stages: [.local, .prod])))
        #expect(!legacy.usesDefaultEnvironment(settings: ProjectSettings(stages: [.local, .prod], prodName: "production")))
        let live = Stage(kind: .prod, environment: "live")
        #expect(!live.usesDefaultEnvironment(settings: nil) && !live.usesDefaultEnvironment(settings: ProjectSettings(stages: [.local, .prod], prodName: "live")))
        // A flag saved on the stage wins over the settings.
        #expect(!Stage(kind: .prod, environment: "production", defaultEnvironment: false).usesDefaultEnvironment(settings: nil))
        #expect(Stage(kind: .prod, environment: "production", defaultEnvironment: true).usesDefaultEnvironment(settings: ProjectSettings(stages: [.local, .prod], prodName: "production")))

        var d = Deliverable(project: "Loja", feature: "Loja", name: "Loja", rollout: "CF-16")
        d.language = .ptBR
        d.scenarios = [AcceptanceScenario(id: "S1", text: "Abre a loja")]
        d.stages = [Stage(kind: .local, card: "CF-14", decided: .approved), Stage(kind: .prod, environment: "production", card: "CF-16")]
        let run = TestRun(stage: .prod, round: 1, checks: [ScenarioCheck(scenario: "S1", result: .doesntWork, saw: "Erro")])
        let unset = ProjectSettings(stages: [.local, .prod]), configured = ProjectSettings(stages: [.local, .prod], prodName: "production")

        for settings in [nil, unset] {
            let plan = testPlan(d, note: nil, settings: settings)
            #expect(plan.stage == .prod && plan.defaultStageName == true)
            #expect(withCoreText(pt) { failureReport(d, run: run, plan: plan) }.contains("em produção (rodada 1)"))
        }
        let configuredPlan = testPlan(d, note: nil, settings: configured)
        #expect(configuredPlan.defaultStageName == false)
        #expect(withCoreText(pt) { failureReport(d, run: run, plan: configuredPlan) }.contains("em production (rodada 1)"))

        var approved = d
        approved.stages[1].decided = .approved
        approved.stages[1].pins = ["acme/shop@abcdef1234567"]
        #expect(withCoreText(pt) { acceptedText(approved, settings: unset) } == "produção em shop@abcdef1")
        #expect(withCoreText(pt) { acceptedText(approved, settings: configured) } == "production em shop@abcdef1")
        #expect("\(withCoreText(pt) { acceptEvent(approved, at: Self.noon, settings: configured) }.changes)".contains("production em shop@abcdef1"))

        // The stuck-stage banner reads the legacy name the same way.
        func stuckBook() -> DeliverableBook {
            var choices = defaultStageChoices(configured)
            choices[1] = StageChoice(kind: .dev, on: false, reason: "not chosen")
            let draft = DeliverableDraft(feature: "Loja", name: "Loja", promise: "Funciona", scenarios: d.scenarios, steps: "Abra", stages: choices)
            var saved = Deliverable(draft: draft, project: "Loja", rollout: nil, estimate: nil, at: Self.noon, stageCards: [.local: "CF-14", .prod: "CF-16"], settings: configured, language: .ptBR)
            saved.stages[2].defaultEnvironment = nil
            var b = DeliverableBook(); _ = b.save(saved, board: [], dispatcher: DispatcherData())
            let cards = [("CF-14", CardStage.done), ("CF-16", CardStage.needsYou)].map { id, st in
                FeatureCard(id: id, project: "Loja", feature: "Loja", seen: SeenCard(title: id, shortLink: id, stage: st, started: true))
            }
            _ = b.look(cards, dispatcher: DispatcherData(cards: ["CF-16": CardState(shortLink: "CF-16", phase: .asking, resumeTo: "building")]))
            return b
        }
        let stuck = stuckBook().deliverables[0]
        #expect(stuck.stuck?.trouble == .question && stuck.stages[2].defaultEnvironment == nil)
        let ptConfiguredHints = withCoreText(pt) { stuck.hints(locale: Locale(identifier: "pt_BR"), settings: configured) }
        #expect(ptConfiguredHints.contains("A etapa production tem uma pergunta para você. Abra o cartão dela para responder."))
        let ptUnsetHints = withCoreText(pt) { stuck.hints(locale: Locale(identifier: "pt_BR"), settings: unset) }
        #expect(ptUnsetHints.contains("A etapa produção tem uma pergunta para você. Abra o cartão dela para responder."))
    }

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

    @Test("F7: stepParts reads the command as a noun after a verb, and adds the verb when the words lack one")
    func stepPartsLocalized() throws {
        let pt = try catalogHook("pt-BR")
        let single = "Execute `swift test` no Terminal."
        let multi = "Execute `/tmp/a.sh`, depois `swift test --filter L10n` no Terminal."

        let enSingle = stepParts(single)
        #expect(enSingle.words == "Execute the command below no Terminal.")
        #expect(enSingle.commands == ["swift test"])
        #expect(stepParts("Run `swift test` in Terminal.").words == "Run the command below in Terminal.")

        // The verb is there: the command reads as a noun.
        let ptSingle = withCoreText(pt) { stepParts(single) }
        #expect(ptSingle.commands == ["swift test"])
        #expect(ptSingle.words == "Execute o comando abaixo no Terminal.")
        let ptMulti = withCoreText(pt) { stepParts(multi) }
        #expect(ptMulti.commands == ["/tmp/a.sh", "swift test --filter L10n"])
        #expect(ptMulti.words == "Execute os comandos abaixo no Terminal.")

        // The verb leads the clause, with words between it and the command.
        #expect(withCoreText(pt) { stepParts("Execute novamente `swift test` no Terminal.") }.words == "Execute novamente o comando abaixo no Terminal.")
        #expect(withCoreText(pt) { stepParts("No Terminal, rode de novo `swift build`, depois `swift test`.") }.words
            == "No Terminal, rode de novo os comandos abaixo.")

        // A preposition right before the command takes it as a noun.
        #expect(withCoreText(pt) { stepParts("Valide com `swift test`.") }.words == "Valide com o comando abaixo.")
        // After "e", the command starts its own action, so earlier words don't count.
        #expect(withCoreText(pt) { stepParts("Abra o Terminal com o perfil padrão e `swift test` para validar a instalação.") }.words
            == "Abra o Terminal com o perfil padrão e execute o comando abaixo para validar a instalação.")

        // No verb before the command: the phrase brings its own.
        #expect(withCoreText(pt) { stepParts("No Terminal, `swift test` para validar a instalação.") }.words
            == "No Terminal, execute o comando abaixo para validar a instalação.")
        #expect(withCoreText(pt) { stepParts("No Terminal, `swift build`, depois `swift test` para validar a instalação.") }.words
            == "No Terminal, execute os comandos abaixo para validar a instalação.")
        let optional = withCoreText(pt) { stepParts("Opcional: `/tmp/l10n-smoke.sh`, depois `swift test --filter L10n`.") }
        #expect(optional.words == "Opcional: execute os comandos abaixo.")
        #expect(optional.commands == ["/tmp/l10n-smoke.sh", "swift test --filter L10n"])

        // Command-only step still drops words in PT-BR.
        let ptOnly = withCoreText(pt) { stepParts("`bash scripts/start.sh`") }
        #expect(ptOnly.words.isEmpty && ptOnly.commands == ["bash scripts/start.sh"])
    }

    @Test("F4: acceptedText and OpenNote.pinsLine localize all states in PT-BR while preserving pins and configured env names")
    func shippedLocalized() throws {
        let pt = try catalogHook("pt-BR")
        let defaultProd = ProjectSettings(stages: [.local, .prod])
        let configuredProd = ProjectSettings(stages: [.local, .prod], prodName: "production")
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

        // Approved with pins (generated default production -> produção)
        var withPins = makeBook(defaultProd)
        _ = withPins.look(board(["CF-14": .done, "CF-16": .needsYou]), dispatcher: disp)
        withPins.approveStage(withPins.deliverables[0].id, pins: ["acme/shop@abcdef1234567"], link: nil, now: Self.noon, note: "Builder | Link: x\nPinned: acme/shop@abcdef1234567")
        let dPins = withPins.deliverables[0]
        #expect(withCoreText(pt) { acceptedText(dPins) } == "produção em shop@abcdef1")
        #expect(withCoreText(pt) { dPins.howToOpen[0].pinsLine } == "Roda shop@abcdef1")

        // Configured env name ("production" or "live") is preserved verbatim
        var withConfiguredProd = makeBook(configuredProd)
        _ = withConfiguredProd.look(board(["CF-14": .done, "CF-16": .needsYou]), dispatcher: disp)
        withConfiguredProd.approveStage(withConfiguredProd.deliverables[0].id, pins: ["acme/shop@abcdef1234567"], link: nil, now: Self.noon, note: "Builder | Link: x")
        #expect(withCoreText(pt) { acceptedText(withConfiguredProd.deliverables[0]) } == "production em shop@abcdef1")

        var withLive = makeBook(liveSettings)
        _ = withLive.look(board(["CF-14": .done, "CF-16": .needsYou]), dispatcher: disp)
        withLive.approveStage(withLive.deliverables[0].id, pins: ["acme/shop@abcdef1234567"], link: nil, now: Self.noon, note: "Builder | Link: x")
        #expect(withCoreText(pt) { acceptedText(withLive.deliverables[0]) } == "live em shop@abcdef1")

        // Approved on card (no pins recorded)
        var onCard = makeBook(defaultProd)
        _ = onCard.look(board(["CF-14": .done, "CF-16": .done]), dispatcher: DispatcherData())
        onCard.keepNote(onCard.deliverables[0].id, card: "CF-16", text: "Builder | Link: x")
        let dCard = onCard.deliverables[0]
        let ptCardSummary = withCoreText(pt) { acceptedText(dCard) }
        let ptCardPins = withCoreText(pt) { dCard.howToOpen[0].pinsLine }
        #expect(ptCardSummary == "produção com commits fixados não registrados (aprovada no cartão)")
        #expect(ptCardPins == "Commits fixados não registrados: aprovada no cartão")

        // Not approved on card, no pins
        let plainOpen = OpenNote(stage: Stage(kind: .prod, environment: "production", defaultEnvironment: true, decided: .approved), note: StageNote(), approvedOnCard: false)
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

    @Test("CF-496: stepParts localizes mixed and English-only steps in PT-BR while keeping commands and English mode intact")
    func stepPartsCommonEnglishPhrases() throws {
        let pt = try catalogHook("pt-BR")
        let en = try catalogHook("en")

        // Mixed step (like step 1): command + English parenthetical expected output described in PT-BR with literal for checking.
        let step1 = "`bash scripts/test-mock.sh` (it must end with `all steps passed`)"
        let step1Plain = "`bash scripts/test-mock.sh` (it must end with all steps passed)"
        let ptStep1 = withCoreText(pt) { stepParts(step1) }
        #expect(ptStep1.words == #"execute o comando abaixo (deve terminar indicando que todos os passos passaram: "all steps passed")"#)
        #expect(ptStep1.commands == ["bash scripts/test-mock.sh"])
        let ptStep1Plain = withCoreText(pt) { stepParts(step1Plain) }
        #expect(ptStep1Plain.words == #"execute o comando abaixo (deve terminar indicando que todos os passos passaram: "all steps passed")"#)
        #expect(ptStep1Plain.commands == ["bash scripts/test-mock.sh"])

        // Step 2: status command followed by "and wait until every slot is free".
        let step2 = #"`"$HOME/scripts/slot-run.sh" --status` and wait until every slot is free"#
        let ptStep2 = withCoreText(pt) { stepParts(step2) }
        #expect(ptStep2.words == #""$HOME/scripts/slot-run.sh" --status e aguarde até todas as vagas ficarem livres"#)
        #expect(ptStep2.commands.isEmpty)
        #expect(withCoreText(pt) { stepParts("Wait until every slot is free") } == StepParts(words: "Aguarde até todas as vagas ficarem livres", commands: []))

        // Fully English step (like step 3): Close Cherry Flow.
        let step3 = "Close Cherry Flow"
        #expect(withCoreText(pt) { stepParts(step3) } == StepParts(words: "Feche o Cherry Flow", commands: []))
        #expect(withCoreText(pt) { stepParts("close Cherry Flow") } == StepParts(words: "feche o Cherry Flow", commands: []))

        // Steps 4 and 5: expected terminal outputs described in PT-BR with literal values kept for checking.
        let step4 = "`bash scripts/apply.sh check` (it must print `Ready to apply`)"
        let step5 = "`bash scripts/apply.sh apply` (it must print `ON`)"
        let ptStep4 = withCoreText(pt) { stepParts(step4) }
        #expect(ptStep4.words == #"execute o comando abaixo (deve exibir que está pronto para aplicar: "Ready to apply")"#)
        #expect(ptStep4.commands == ["bash scripts/apply.sh check"])
        let ptStep5 = withCoreText(pt) { stepParts(step5) }
        #expect(ptStep5.words == #"execute o comando abaixo (deve exibir ligado: "ON")"#)
        #expect(ptStep5.commands == ["bash scripts/apply.sh apply"])

        // Steps 8–11: full PT-BR prose with commands and quoted paths preserved verbatim.
        let step8 = "Open Cherry Flow, then Settings, and check the dispatcher folder and the board"
        let ptStep8 = withCoreText(pt) { stepParts(step8) }
        #expect(ptStep8 == StepParts(words: "Abra o Cherry Flow, depois Configurações, e confira a pasta do despachante e o quadro", commands: []))

        let step9 = "When the next Ready card is dispatched, open its builder thread and look for the quoted slot-run.sh and graphify-card.sh paths"
        let ptStep9 = withCoreText(pt) { stepParts(step9) }
        #expect(ptStep9 == StepParts(words: "Quando o próximo cartão em Prontas for despachado, abra a conversa do construtor dele e confira os caminhos entre aspas de slot-run.sh e graphify-card.sh", commands: []))

        // Quoted paths containing " and " stay verbatim; only the conjunction between paths is translated.
        let step9Quoted = #"When the next Ready card is dispatched, open its builder thread and look for the quoted "Research and Development"/slot-run.sh and graphify-card.sh paths"#
        let ptStep9Quoted = withCoreText(pt) { stepParts(step9Quoted) }
        #expect(ptStep9Quoted == StepParts(words: #"Quando o próximo cartão em Prontas for despachado, abra a conversa do construtor dele e confira os caminhos entre aspas de "Research and Development"/slot-run.sh e graphify-card.sh"#, commands: []))

        let step10 = "If something fails within 7 days: `bash scripts/apply.sh undo`"
        let ptStep10 = withCoreText(pt) { stepParts(step10) }
        #expect(ptStep10 == StepParts(words: "Se algo falhar em até 7 dias: execute o comando abaixo", commands: ["bash scripts/apply.sh undo"]))

        let step11 = "After 2026-12-23, delete the Trello item from the Keychain, then `bash scripts/apply.sh retire-trello`"
        let ptStep11 = withCoreText(pt) { stepParts(step11) }
        #expect(ptStep11 == StepParts(words: "Depois de 2026-12-23, apague o item do Trello das Chaves e execute o comando abaixo", commands: ["bash scripts/apply.sh retire-trello"]))

        // Generic fallbacks and word-boundary protection.
        #expect(withCoreText(pt) { stepParts("Wait until the build finishes") }.words == "Aguarde até the build finishes")
        #expect(withCoreText(pt) { stepParts("Await untilled soil") }.words == "Await untilled soil")

        // Commands inside backticks are never altered, both when extracted and when `isCommand` does not recognize them.
        let tricky = "`bash -c 'echo Close Cherry Flow && echo it must print ON'` (it must print `ON`)"
        let ptTricky = withCoreText(pt) { stepParts(tricky) }
        #expect(ptTricky.commands == ["bash -c 'echo Close Cherry Flow && echo it must print ON'"])
        #expect(ptTricky.words == #"execute o comando abaixo (deve exibir ligado: "ON")"#)

        let envPrefixed = "`LC_ALL=C bash -c 'echo Close Cherry Flow'` and wait until every slot is free"
        let ptEnvPrefixed = withCoreText(pt) { stepParts(envPrefixed) }
        #expect(ptEnvPrefixed == StepParts(words: "LC_ALL=C bash -c 'echo Close Cherry Flow' e aguarde até todas as vagas ficarem livres", commands: []))

        // In English (both default and explicit EN hook), every step stays identical to before.
        for hook in [nil as CoreTextHook?, en] {
            let run: (String) -> StepParts = { step in hook.map { withCoreText($0) { stepParts(step) } } ?? stepParts(step) }
            #expect(run(step1) == StepParts(words: "run the command below (it must end with all steps passed)", commands: ["bash scripts/test-mock.sh"]))
            #expect(run(step2) == StepParts(words: #""$HOME/scripts/slot-run.sh" --status and wait until every slot is free"#, commands: []))
            #expect(run(step3) == StepParts(words: "Close Cherry Flow", commands: []))
            #expect(run(step4) == StepParts(words: "run the command below (it must print Ready to apply)", commands: ["bash scripts/apply.sh check"]))
            #expect(run(step5) == StepParts(words: "run the command below (it must print ON)", commands: ["bash scripts/apply.sh apply"]))
            #expect(run(step8) == StepParts(words: step8, commands: []))
            #expect(run(step9) == StepParts(words: step9, commands: []))
            #expect(run(step10) == StepParts(words: "If something fails within 7 days: run the command below", commands: ["bash scripts/apply.sh undo"]))
            #expect(run(step11) == StepParts(words: "After 2026-12-23, delete the Trello item from the Keychain, then run the command below", commands: ["bash scripts/apply.sh retire-trello"]))
        }
    }
}
