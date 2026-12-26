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
}
