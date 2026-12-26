import Foundation
import Testing
@testable import CherryCore

// CF-601: the AI step of the first run. Plain choices (ChatGPT, Claude, Gemini), connected ones first, and one plain
// pt-BR phrase per OnboardingState, with no Terminal, tool name or technical message (S1).

@Suite struct FirstRunAITests {
    static let step = "Sources/CherryFlow/FirstRunAIStep.swift"
    static let catalog = "Sources/CherryFlow/Resources/FirstRunAI.xcstrings"

    static let everyState: [OnboardingState] = [
        .needsConsent, .notFound, .installing, .needsLogin, .loggingIn, .connected, .tooOld, .apiKeyOnly,
        .failed("Open Terminal and run npm"),
    ]

    /// Translates `coreText` with the pt-BR values of the real catalogs, like the app does in Portuguese.
    static func portuguese() throws -> CoreTextHook {
        let tables = try catalogStrings()
        let values = tables.mapValues { $0.compactMapValues { plainValue($0, "pt-BR") } }
        return { key, table in values[table]?[key] ?? key }
    }

    // MARK: Choices

    @Test("S1 conectadas primeiro, com rótulos leigos") func connectedFirst() {
        let states: [AgentProvider: OnboardingState] = [.codex: .needsLogin, .claudeAgent: .connected, .antigravity: .needsConsent]
        let choices = firstRunAIChoices(states: states, connectable: [.codex, .claudeAgent])
        #expect(choices.map(\.provider) == [.claudeAgent, .codex])
        #expect(choices.map(\.label) == ["Claude", "ChatGPT"])
        #expect(choices.map(\.ready) == [true, false])
        #expect(choices.map(\.status) == ["Ready to use", nil])
    }

    @Test("S1 sem conectadas, o ChatGPT vem primeiro") func chatGPTFirst() {
        let states: [AgentProvider: OnboardingState] = [.codex: .notFound, .claudeAgent: .needsLogin]
        let choices = firstRunAIChoices(states: states, connectable: [.codex, .claudeAgent])
        #expect(choices.map(\.label) == ["ChatGPT", "Claude"])
        #expect(choices.allSatisfy { !$0.ready && $0.status == nil })
    }

    @Test("S1 várias conectadas seguem ChatGPT, Claude, Gemini") func connectedOrder() {
        let states: [AgentProvider: OnboardingState] = [.codex: .connected, .claudeAgent: .connected, .antigravity: .connected]
        let choices = firstRunAIChoices(states: states, connectable: [])
        #expect(choices.map(\.label) == ["ChatGPT", "Claude", "Gemini"])
        #expect(choices.allSatisfy { $0.ready && $0.status == "Ready to use" })
    }

    @Test("Decided: Gemini conectado aparece, pronto para usar") func geminiConnected() {
        let choices = firstRunAIChoices(states: [.antigravity: .connected, .codex: .needsLogin], connectable: [.codex, .claudeAgent, .antigravity])
        #expect(choices.map(\.label) == ["Gemini", "ChatGPT", "Claude"])
        #expect(choices.first?.status == "Ready to use")
    }

    @Test("Decided: Gemini fora da lista em qualquer outro estado", arguments: everyState.filter { $0 != .connected })
    func geminiAbsent(state: OnboardingState) {
        let choices = firstRunAIChoices(states: [.antigravity: state], connectable: [.codex, .claudeAgent, .antigravity])
        #expect(!choices.contains { $0.provider == .antigravity })
    }

    @Test("Decided: sem o connect de um clique na branch, só aparece o que já está conectado") func onlyConnectedWithoutOneClick() {
        let states: [AgentProvider: OnboardingState] = [.codex: .needsLogin, .claudeAgent: .connected]
        #expect(firstRunAIChoices(states: states, connectable: []).map(\.provider) == [.claudeAgent])
        #expect(firstRunAIChoices(states: states).map(\.provider) == firstRunAIChoices(states: states, connectable: firstRunAIConnectable).map(\.provider))
        #expect(firstRunAIChoices(states: [:], connectable: []).isEmpty)
    }

    @Test("S1 um provedor sem estado lido conta como não conectado") func missingState() {
        let choices = firstRunAIChoices(states: [:], connectable: [.codex])
        #expect(choices.map(\.provider) == [.codex])
        #expect(choices.first?.ready == false)
    }

    @Test("S1 rótulos e estado em pt-BR") func choicesInPortuguese() throws {
        let hook = try Self.portuguese()
        let choices = withCoreText(hook) { firstRunAIChoices(states: [.codex: .connected, .claudeAgent: .needsLogin], connectable: [.claudeAgent]) }
        #expect(choices.map(\.label) == ["ChatGPT", "Claude"])
        #expect(choices.first?.status == "Pronta para usar")
    }

    // MARK: Messages

    @Test("S1 uma frase leiga para cada estado") func messages() {
        #expect(firstRunAIMessage(.needsConsent) == "This AI can't be prepared here yet.")
        #expect(firstRunAIMessage(.notFound) == "We couldn't find this AI on your Mac yet.")
        #expect(firstRunAIMessage(.installing) == "Getting this AI ready. This can take a few minutes.")
        #expect(firstRunAIMessage(.needsLogin) == "Sign in to your account to continue.")
        #expect(firstRunAIMessage(.loggingIn) == "Finish signing in in the window that opened.")
        #expect(firstRunAIMessage(.connected) == "Ready to use")
        #expect(firstRunAIMessage(.tooOld) == "This AI needs an update before you can use it.")
        #expect(firstRunAIMessage(.apiKeyOnly) == "This AI is tied to a developer account. Sign in with your usual account.")
        #expect(firstRunAIMessage(.failed("Open Terminal and run npm")) == "Something went wrong while getting this AI ready.")
        #expect(firstRunAIRetry == "Try again")
        #expect(firstRunAINotPreparable == "This AI can't be prepared here yet.")
    }

    @Test("S1 frases em pt-BR") func messagesInPortuguese() throws {
        let hook = try Self.portuguese()
        withCoreText(hook) {
            #expect(firstRunAIMessage(.notFound) == "Ainda não encontramos esta IA no seu Mac.")
            #expect(firstRunAIMessage(.installing) == "Preparando esta IA. Isso pode levar alguns minutos.")
            #expect(firstRunAIMessage(.needsLogin) == "Entre na sua conta para continuar.")
            #expect(firstRunAIMessage(.loggingIn) == "Termine de entrar na janela que abriu.")
            #expect(firstRunAIMessage(.tooOld) == "Esta IA precisa ser atualizada antes de você usar.")
            #expect(firstRunAIMessage(.apiKeyOnly) == "Esta IA está ligada a uma conta de desenvolvedor. Entre com a sua conta de sempre.")
            #expect(firstRunAIMessage(.failed("x")) == "Algo deu errado ao preparar esta IA.")
            #expect(firstRunAIMessage(.connected) == "Pronta para usar")
            #expect(firstRunAIRetry == "Tentar de novo")
            #expect(firstRunAINotPreparable == "Esta IA ainda não pode ser preparada aqui")
        }
    }

    @Test("S1 o texto de .failed nunca aparece", arguments: ["Open Terminal and run npm", "codex login failed: OAuth token", ""])
    func failedTextHidden(detail: String) throws {
        let english = firstRunAIMessage(.failed(detail))
        let portuguese = withCoreText(try Self.portuguese()) { firstRunAIMessage(.failed(detail)) }
        for text in [english, portuguese] {
            if !detail.isEmpty { #expect(!text.contains(detail)) }
            #expect(technicalWords(in: text) == [])
        }
    }

    @Test("S1 nenhuma palavra técnica nas frases devolvidas", arguments: everyState)
    func noTechnicalWordsInMessages(state: OnboardingState) throws {
        let portuguese = withCoreText(try Self.portuguese()) { firstRunAIMessage(state) }
        #expect(technicalWords(in: firstRunAIMessage(state)) == [])
        #expect(technicalWords(in: portuguese) == [])
    }

    @Test("S1 nenhuma palavra técnica nos rótulos") func noTechnicalWordsInChoices() {
        let states = Dictionary(uniqueKeysWithValues: AgentProvider.allCases.map { ($0, OnboardingState.connected) })
        for choice in firstRunAIChoices(states: states, connectable: Set(AgentProvider.allCases)) {
            #expect(technicalWords(in: choice.label) == [])
            #expect(technicalWords(in: choice.status ?? "") == [])
        }
        #expect(technicalWords(in: firstRunAIRetry) == [])
        #expect(technicalWords(in: firstRunAINotPreparable) == [])
    }

    // MARK: Round 1 of the review

    @Test("F1 só termina com a primeira execução aberta no passo .ai") func mayFinishOnlyOnAIStep() {
        #expect(firstRunAIMayFinish(open: true, step: .ai))
        #expect(!firstRunAIMayFinish(open: false, step: .ai), "Fechar")
        #expect(!firstRunAIMayFinish(open: true, step: .look), "Voltar")
        #expect(!firstRunAIMayFinish(open: true, step: .generating), "já seguiu")
        #expect(!firstRunAIMayFinish(open: true, step: nil))
    }

    @Test("F1 a verificação vale só para a tentativa ativa, e sair da tela a invalida") func attemptInvalidatedOnLeave() throws {
        let lines = try sourceLines(Self.step)
        let source = lines.joined(separator: "\n")
        #expect(source.contains(".onDisappear { flow?.leave() }"))
        let leave = try #require(lines.firstIndex { $0.contains("func leave()") })
        #expect(lines[leave...].prefix { !$0.hasPrefix("    }") }.contains { $0.contains("attempt += 1") })
        let choose = try #require(lines.firstIndex { $0.contains("func choose(") })
        let body = lines[choose...].prefix { !$0.hasPrefix("    }") }.joined(separator: "\n")
        #expect(body.contains("attempt += 1"))
        #expect(body.contains("guard attempt == token"))
        let model = try sourceLines("Sources/CherryFlow/AppModel+FirstRun18.swift")
        let start = try #require(model.firstIndex { $0.contains("func firstRunAIConnected(") })
        let guardLine = try #require(model[start...].first { $0.contains("guard ") })
        #expect(guardLine.contains("firstRunAIMayFinish(open: firstRunOpen, step: firstRun18.state?.step)"))
    }

    @Test("F2 provedores ainda em verificação continuam salvos") func pendingProvidersKept() {
        let saved = firstRunAIProvidersToSave(
            chosen: .codex, states: [.codex: .connected], registered: [.claudeAgent, .antigravity], pending: [.claudeAgent, .antigravity])
        #expect(saved == [.claudeAgent, .codex, .antigravity])
    }

    @Test("F2 um provedor registrado sem estado lido, ou com falha, continua salvo") func unreadOrFailedKept() {
        let saved = firstRunAIProvidersToSave(
            chosen: .codex, states: [.codex: .connected, .antigravity: .failed("x")], registered: [.claudeAgent, .antigravity], pending: [])
        #expect(saved == [.claudeAgent, .codex, .antigravity])
    }

    @Test("F2 um provedor lido como desconectado sai, e um não registrado não entra") func knownStatesDecide() {
        let saved = firstRunAIProvidersToSave(
            chosen: .claudeAgent, states: [.claudeAgent: .connected, .codex: .needsLogin, .antigravity: .needsConsent],
            registered: [.codex], pending: [.antigravity])
        #expect(saved == [.claudeAgent])
        let connected = firstRunAIProvidersToSave(chosen: .codex, states: [.codex: .connected, .claudeAgent: .connected], registered: [], pending: [])
        #expect(connected == [.claudeAgent, .codex])
    }

    @Test("F2 o passo salva com firstRunAIProvidersToSave") func stepUsesProvidersToSave() throws {
        let source = try sourceLines(Self.step).joined(separator: "\n")
        #expect(source.contains("firstRunAIProvidersToSave("))
        #expect(source.contains("registered: model.registeredOnboardingProviders"))
    }

    // MARK: Catalog and screen

    @Test("S1 catálogo sem palavra técnica") func catalogHasNoTechnicalWords() throws {
        let data = try Data(contentsOf: packageRoot.appendingPathComponent(Self.catalog))
        #expect(technicalWordsInCatalog(data) == [:])
    }

    @Test("S1 catálogo traduzido, com probe e os textos combinados") func catalogTranslated() throws {
        let data = try Data(contentsOf: packageRoot.appendingPathComponent(Self.catalog))
        #expect(catalogProblems(data) == [])
        let strings = try #require(try catalogStrings()["FirstRunAI"])
        func pt(_ key: String) -> String? { plainValue(strings[key], "pt-BR") }
        #expect(pt("probe") == "Português (Brasil)")
        #expect(plainValue(strings["probe"], "en") == "English")
        #expect(pt("I use %@") == "Uso o %@")
        #expect(pt("I don't have one: create a free ChatGPT account") == "Não tenho: criar conta grátis do ChatGPT")
        #expect(pt("I created it, sign in") == "Já criei, entrar")
        #expect(pt("Try again") == "Tentar de novo")
        #expect(pt("Ready to use") == "Pronta para usar")
        #expect(pt("This AI can't be prepared here yet.") == "Esta IA ainda não pode ser preparada aqui")
    }

    @Test("S1 tela do passo sem texto fora do catálogo") func stepHasNoBareText() throws {
        let lines = try sourceLines(Self.step)
        #expect(unlocalizedLiterals(in: lines) == [])
        #expect(untranslatedSentences(in: lines, allow: "FirstRunAI") == [])
    }

    @Test("S1 o passo .ai mostra FirstRunAIStep, não o espaço reservado") func viewUsesStep() throws {
        let view = try sourceLines("Sources/CherryFlow/FirstRunView.swift").joined(separator: "\n")
        #expect(view.contains("case .ai: FirstRunAIStep()"))
        #expect(!view.contains("FirstRunAIStepPlaceholder"))
    }

    @Test("S1 a única saída do app é https://chatgpt.com/") func onlyChatGPTLeavesTheApp() throws {
        let source = try sourceLines(Self.step).joined(separator: "\n")
        let urls = source.components(separatedBy: "\"").filter { $0.hasPrefix("http") }
        #expect(urls == ["https://chatgpt.com/"])
        #expect(source.components(separatedBy: "NSWorkspace.shared.open(").count == 2)
    }

    @Test("S3 ao conectar grava a IA, salva os provedores e vai para a geração, nessa ordem") func connectedSavesThenGenerates() throws {
        let lines = try sourceLines("Sources/CherryFlow/AppModel+FirstRun18.swift")
        let start = try #require(lines.firstIndex { $0.contains("func firstRunAIConnected(") })
        let body = lines[start...].prefix { !$0.hasPrefix("    }") }.joined(separator: "\n")
        let provider = try #require(body.range(of: "$0.provider = provider.rawValue"))
        let save = try #require(body.range(of: "try saveOnboarding(connected:"))
        let step = try #require(body.range(of: "$0.step = .generating"))
        #expect(provider.lowerBound < save.lowerBound && save.lowerBound < step.lowerBound)
    }
}
