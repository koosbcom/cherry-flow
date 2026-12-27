import Foundation
import Testing

// CF-623: the infra diagram view reads its text from InfraDiagram.xcstrings, in English and pt-BR.
// The helpers come from LocalizationCatalogTests.swift; they read the sources as text, so this runs on Linux too.

@Suite struct InfraDiagramLocalizationTests {
    static let view = "Sources/CherryFlow/InfraDiagramView.swift"

    @Test("CF-623 every SwiftUI literal in the infra diagram view names the bundle") func noBareLiterals() throws {
        #expect(unlocalizedLiterals(in: try sourceLines(Self.view)) == [])
    }

    @Test("CF-623 every English sentence in the infra diagram view is translated") func noBareSentences() throws {
        #expect(untranslatedSentences(in: try sourceLines(Self.view), allow: "InfraDiagram") == [])
    }

    @Test("CF-623 InfraDiagram.xcstrings is complete in pt-BR and has the probe") func catalogComplete() throws {
        let url = packageRoot.appendingPathComponent("Sources/CherryFlow/Resources/InfraDiagram.xcstrings")
        #expect(catalogProblems(try Data(contentsOf: url)) == [])
        let root = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        let strings = root?["strings"] as? [String: Any] ?? [:]
        func value(_ key: String, _ lang: String) -> String? {
            let entry = (strings[key] as? [String: Any])?["localizations"] as? [String: Any]
            return ((entry?[lang] as? [String: Any])?["stringUnit"] as? [String: Any])?["value"] as? String
        }
        #expect(value("probe", "en") == "English")
        #expect(value("probe", "pt-BR") == "Português (Brasil)")
        #expect(value("Infrastructure", "pt-BR") == "Infraestrutura")
        #expect(value("Support items", "pt-BR") == "Itens de apoio")
        #expect(value("fake", "pt-BR") == "falso")
    }
}
