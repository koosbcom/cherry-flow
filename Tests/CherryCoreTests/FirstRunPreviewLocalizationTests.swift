import Foundation
import Testing
@testable import CherryCore

// CF-602: the generating and preview screens read their text from FirstRunPreview.xcstrings, in plain words with no
// technical jargon. The SwiftUI app does not build in the test target, so the source checks read its files.

@Suite struct FirstRunPreviewLocalizationTests {
    static let files = ["Sources/CherryFlow/FirstRunPreviewStep.swift", "Sources/CherryFlow/AppModel+FirstRunPreview18.swift"]
    static let catalog = "Sources/CherryFlow/Resources/FirstRunPreview.xcstrings"

    @Test("S1 telas da prévia sem texto fora do catálogo") func noBareText() throws {
        for file in Self.files {
            let lines = try sourceLines(file)
            #expect(unlocalizedLiterals(in: lines) == [], "\(file)")
            #expect(untranslatedSentences(in: lines, allow: "FirstRunPreview") == [], "\(file)")
        }
    }

    @Test("S1 catálogo da prévia sem palavra técnica") func noTechnicalWords() throws {
        let data = try Data(contentsOf: packageRoot.appendingPathComponent(Self.catalog))
        #expect(technicalWordsInCatalog(data) == [:])
    }

    @Test("S1 catálogo da prévia traduzido, com probe em português") func catalogTranslated() throws {
        let data = try Data(contentsOf: packageRoot.appendingPathComponent(Self.catalog))
        #expect(catalogProblems(data) == [])
        let strings = try #require(try catalogStrings()["FirstRunPreview"])
        #expect(plainValue(strings["probe"], "pt-BR") == "Português (Brasil)")
        #expect(plainValue(strings["probe"], "en") == "English")
    }

    @Test("S1 S2 os textos combinados estão no catálogo") func agreedTexts() throws {
        let strings = try #require(try catalogStrings()["FirstRunPreview"])
        func pt(_ key: String) -> String? { plainValue(strings[key], "pt-BR") }
        #expect(pt("Creating screen %lld of %lld…") == "Criando a tela %lld de %lld…")
        #expect(pt("Cancel") == "Cancelar")
        #expect(pt("Try again") == "Tentar de novo")
        #expect(pt("What do you want to change?") == "O que você quer mudar?")
        #expect(pt("Change") == "Mudar")
        #expect(pt("Undo") == "Desfazer")
        #expect(pt("Keep") == "Guardar")
        #expect(pt("Start over") == "Recomeçar")
        #expect(pt("Your idea") == "Sua ideia")
    }

    @Test("CF-602 the web view decides only by previewNavigationAllowed") func webViewUsesTheRule() throws {
        let lines = try sourceLines("Sources/CherryFlow/PreviewWebView.swift")
        let source = lines.joined(separator: "\n")
        #expect(source.contains("loadFileURL("))
        #expect(source.contains("allowingReadAccessTo: folder"))
        let decide = try #require(lines.firstIndex { $0.contains("decidePolicyFor navigationAction") })
        let end = lines[decide...].firstIndex { $0.hasPrefix("        }") } ?? lines.endIndex
        let body = lines[decide..<end].joined(separator: "\n")
        #expect(body.contains("previewNavigationAllowed("))
        for rule in ["scheme", "http", "hasPrefix", "host", "isFileURL"] {
            #expect(!body.contains(rule), "the delegate keeps no rule of its own: \(rule)")
        }
    }

    @Test("S3 opening the step follows previewResume and calls retry") func stepFollowsResume() throws {
        let source = try sourceLines("Sources/CherryFlow/AppModel+FirstRunPreview18.swift").joined(separator: "\n")
        #expect(source.contains("previewResume(state:"))
        #expect(source.contains("case .retryGeneration"))
        #expect(source.contains(".retry()"))
    }

    @Test("S2 the Overview offers 'Your idea' when the launch says so") func overviewOffersIdea() throws {
        let overview = try sourceLines("Sources/CherryFlow/OverviewView.swift").joined(separator: "\n")
        #expect(overview.contains("FirstRunIdeaCard()"))
        let model = try sourceLines("Sources/CherryFlow/AppModel+FirstRunPreview18.swift").joined(separator: "\n")
        #expect(model.contains("== .overviewIdea"))
        #expect(model.contains("prepareFirstRun(at: .preview)"))
    }
}
