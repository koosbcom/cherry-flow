import Foundation
import Testing
@testable import CherryCore

// CF-600: the first-run screens (idea, kind, look) read their text from FirstRun.xcstrings, in plain words with no
// technical jargon, and the launch opens them in the main window instead of the provider setup window.

@Suite struct FirstRunLocalizationTests {
    static let files = ["Sources/CherryFlow/FirstRunView.swift", "Sources/CherryFlow/AppModel+FirstRun18.swift"]
    static let catalog = "Sources/CherryFlow/Resources/FirstRun.xcstrings"

    @Test("S1 telas da primeira execução sem texto fora do catálogo") func noBareText() throws {
        for file in Self.files {
            let lines = try sourceLines(file)
            #expect(unlocalizedLiterals(in: lines) == [], "\(file)")
            #expect(untranslatedSentences(in: lines, allow: "FirstRun") == [], "\(file)")
        }
    }

    @Test("S1 catálogo sem palavra técnica") func noTechnicalWords() throws {
        let data = try Data(contentsOf: packageRoot.appendingPathComponent(Self.catalog))
        #expect(technicalWordsInCatalog(data) == [:])
    }

    @Test("S1 catálogo traduzido, com probe em português") func catalogTranslated() throws {
        let data = try Data(contentsOf: packageRoot.appendingPathComponent(Self.catalog))
        #expect(catalogProblems(data) == [])
        let strings = try #require(try catalogStrings()["FirstRun"])
        #expect(plainValue(strings["probe"], "pt-BR") == "Português (Brasil)")
        #expect(plainValue(strings["probe"], "en") == "English")
    }

    @Test("S1 os textos combinados estão no catálogo") func agreedTexts() throws {
        let strings = try #require(try catalogStrings()["FirstRun"])
        func pt(_ key: String) -> String? { plainValue(strings[key], "pt-BR") }
        #expect(pt("Like Uber, but for horses") == "Como Uber, mas para cavalos")
        #expect(pt("Phone app") == "App de celular")
        #expect(pt("Website") == "Site")
        #expect(pt("Continue") == "Continuar")
        #expect(pt("Back") == "Voltar")
        #expect(pt("Close") == "Fechar")
        #expect(pt("Continue your idea") == "Continuar sua ideia")
        // The four looks decided on 2026-12-25, in order.
        #expect(pt("Light and clean") == "Claro e limpo")
        #expect(pt("Dark and elegant") == "Escuro elegante")
        #expect(pt("Colorful and fun") == "Colorido e divertido")
        #expect(pt("Nature") == "Natureza")
    }

    @Test("S5 com .open a janela de provedores não abre") func openSkipsProviderWindow() throws {
        let lines = try sourceLines("Sources/CherryFlow/CherryFlowApp.swift")
        let source = lines.joined(separator: "\n")
        #expect(source.contains("firstRunLaunch("))
        #expect(source.contains("firstRunOpen = true"))
        // The only place that creates OnboardingWindow sits behind openOnboardingIfNeeded, which `.open` skips.
        let open = try #require(lines.firstIndex { $0.contains("case .open") })
        let next = lines[(open + 1)...].firstIndex { $0.contains("case ") || $0.contains("default:") } ?? lines.endIndex
        #expect(!lines[open..<next].contains { $0.contains("openOnboardingIfNeeded") || $0.contains("OnboardingWindow(") })
    }

    // Round 1 of the review. The SwiftUI app does not build in the test target, so these read its source.
    static func body(_ lines: [String], from start: String) throws -> [String] {
        let first = try #require(lines.firstIndex { $0.contains(start) })
        let end = lines[(first + 1)...].firstIndex { $0.hasPrefix("    func ") || $0.hasPrefix("    private func ") || $0.hasPrefix("    /// ") } ?? lines.endIndex
        return Array(lines[first..<end])
    }

    @Test("S3 ao iniciar com a sessão, .open fica para a primeira janela") func openKeptAtLogin() throws {
        let lines = try sourceLines("Sources/CherryFlow/CherryFlowApp.swift")
        let open = try #require(lines.first { $0.contains("case .open") })
        #expect(!open.contains("atLogin"), "a login launch must keep the first run for the first window")
        let block = try Self.body(lines, from: "case .open")
        #expect(block.contains { $0.contains("checkedOnboarding = true") })
        #expect(block.contains { $0.contains("if !atLogin") && $0.contains("showWindow()") })
    }

    @Test("S3 fechar tenta gravar de novo o que não foi gravado") func closeRetriesSave() throws {
        let lines = try sourceLines("Sources/CherryFlow/AppModel+FirstRun18.swift")
        let close = try Self.body(lines, from: "func closeFirstRun()")
        #expect(close.contains { $0.contains("saveFailed") })
        #expect(close.contains { $0.contains("saveFirstRun(") })
    }

    @Test("S5 a demonstração não lê o rascunho real") func sampleReadsNoRealFile() throws {
        let source = try sourceLines("Sources/CherryFlow/AppModel+FirstRun18.swift").joined(separator: "\n")
        #expect(source.contains("var firstRunStore: FirstRunStore? { sample ? nil : FirstRunStore(folder: AppModel.support) }"))
        #expect(source.components(separatedBy: "FirstRunStore(folder:").count == 2)
        #expect(!source.contains("firstRunStore.load()"), "every read goes through the optional store")
    }

    // Round 2 of the review.
    @Test("S3 reabrir depois do login mostra a primeira execução, não os provedores") func reopenShowsFirstRun() throws {
        let lines = try sourceLines("Sources/CherryFlow/CherryFlowApp.swift")
        let start = try #require(lines.firstIndex { $0.contains("func applicationShouldHandleReopen") })
        let reopen = Array(lines[start...].prefix { !$0.hasPrefix("    }") })
        let onboarding = reopen.filter { $0.contains("openOnboardingIfNeeded") }
        #expect(onboarding.count == 1)
        #expect(onboarding.allSatisfy { $0.contains("if !AppModel.shared.firstRunOpen { openOnboardingIfNeeded() }") })
    }

    @Test("S3 comandos de menu só seguem quando a primeira execução fechou") func commandsWaitForClose() throws {
        let app = try sourceLines("Sources/CherryFlow/CherryFlowApp.swift")
        let calls = app.filter { $0.contains("closeFirstRun()") }
        #expect(calls.count == 3)
        #expect(calls.allSatisfy { $0.contains("guard model.closeFirstRun() else { return }") })
        let model = try sourceLines("Sources/CherryFlow/AppModel+FirstRun18.swift")
        #expect(model.contains { $0.contains("@discardableResult func closeFirstRun() -> Bool") })
    }
}
