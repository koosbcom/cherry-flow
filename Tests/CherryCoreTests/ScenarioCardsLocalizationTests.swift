import Foundation
import Testing

// CF-590: the scenario cards read their text from ScenarioCards.xcstrings, in English and pt-BR.
// The helpers come from LocalizationCatalogTests.swift; they read the sources as text, so this runs on Linux too.

@Suite struct ScenarioCardsLocalizationTests {
    static let sources = [("Sources/CherryFlow/TestPanel.swift", "Deliverables"), ("Sources/CherryCore/ScenarioCards.swift", "ScenarioCards")]

    @Test("CF-590 every SwiftUI literal in the scenario card sources names the bundle") func noBareLiterals() throws {
        for (file, _) in Self.sources {
            #expect(unlocalizedLiterals(in: try sourceLines(file)) == [], "\(file)")
        }
    }

    @Test("CF-590 every English sentence in the scenario card sources is translated") func noBareSentences() throws {
        for (file, allow) in Self.sources {
            #expect(untranslatedSentences(in: try sourceLines(file), allow: allow) == [], "\(file)")
        }
    }

    @Test("CF-590 ScenarioCards.xcstrings is complete in pt-BR and has the probe") func catalogComplete() throws {
        let url = packageRoot.appendingPathComponent("Sources/CherryFlow/Resources/ScenarioCards.xcstrings")
        #expect(catalogProblems(try Data(contentsOf: url)) == [])
        let root = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        let strings = root?["strings"] as? [String: Any] ?? [:]
        func value(_ key: String, _ lang: String) -> String? {
            let entry = (strings[key] as? [String: Any])?["localizations"] as? [String: Any]
            return ((entry?[lang] as? [String: Any])?["stringUnit"] as? [String: Any])?["value"] as? String
        }
        #expect(value("probe", "en") == "English")
        #expect(value("probe", "pt-BR") == "Português (Brasil)")
        #expect(value("Look for: %@", "pt-BR") == "O que olhar: %@")
        #expect(value("Go to the test", "pt-BR") == "Ir para o teste")
    }
}
