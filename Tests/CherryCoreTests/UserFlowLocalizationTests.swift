import Foundation
import Testing

// CF-587: the user flow diagram and the full-text tile read their text from UserFlow.xcstrings, in English and pt-BR.
// The helpers come from LocalizationCatalogTests.swift; they read the sources as text, so this runs on Linux too.

@Suite struct UserFlowLocalizationTests {
    static let views = ["Sources/CherryFlow/UserFlowDiagram.swift", "Sources/CherryFlow/FullTextTile.swift"]

    @Test("CF-587 every SwiftUI literal in the user flow views names the bundle", arguments: views) func noBareLiterals(_ file: String) throws {
        #expect(unlocalizedLiterals(in: try sourceLines(file)) == [])
    }

    @Test("CF-587 every English sentence in the user flow views is translated", arguments: views) func noBareSentences(_ file: String) throws {
        #expect(untranslatedSentences(in: try sourceLines(file), allow: "UserFlow") == [])
    }

    @Test("CF-587 UserFlow.xcstrings is complete in pt-BR and has the probe") func catalogComplete() throws {
        let url = packageRoot.appendingPathComponent("Sources/CherryFlow/Resources/UserFlow.xcstrings")
        #expect(catalogProblems(try Data(contentsOf: url)) == [])
        let root = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        let strings = root?["strings"] as? [String: Any] ?? [:]
        func value(_ key: String, _ lang: String) -> String? {
            let entry = (strings[key] as? [String: Any])?["localizations"] as? [String: Any]
            return ((entry?[lang] as? [String: Any])?["stringUnit"] as? [String: Any])?["value"] as? String
        }
        #expect(value("probe", "en") == "English")
        #expect(value("probe", "pt-BR") == "Português (Brasil)")
        #expect(value("User flow", "pt-BR") == "Fluxo do usuário")
    }
}
