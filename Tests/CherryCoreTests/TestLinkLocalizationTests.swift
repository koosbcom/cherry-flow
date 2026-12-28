import Foundation
import Testing

// CF-632: the dev stage's test link panel reads its text from TestLink.xcstrings, in English and pt-BR. What goes to the
// vault stays English and is listed in Fixtures/machine-read/TestLink.txt.
// The helpers come from LocalizationCatalogTests.swift; they read the sources as text, so this runs on Linux too.

@Suite struct TestLinkLocalizationTests {
    static let views = ["Sources/CherryFlow/TestLinkPanel.swift"]
    static let logic = ["Sources/CherryFlow/AppModel+TestLink.swift", "Sources/CherryCore/TestLinkScreen.swift"]

    @Test("CF-632 every SwiftUI literal in the test link panel names the bundle", arguments: views + logic) func noBareLiterals(_ file: String) throws {
        #expect(unlocalizedLiterals(in: try sourceLines(file)) == [])
    }

    @Test("CF-632 every English sentence in the test link files is translated or machine-read", arguments: views + logic)
    func noBareSentences(_ file: String) throws {
        #expect(untranslatedSentences(in: try sourceLines(file), allow: "TestLink") == [])
    }

    @Test("CF-632 every machine-read line carries a reason") func allowlistHasReasons() throws {
        let file = packageRoot.appendingPathComponent("Tests/CherryCoreTests/Fixtures/machine-read/TestLink.txt")
        #expect(parseMachineRead(try String(contentsOf: file, encoding: .utf8)).missingReason == [])
    }

    @Test("CF-632 TestLink.xcstrings is complete in pt-BR and has the probe") func catalogComplete() throws {
        let url = packageRoot.appendingPathComponent("Sources/CherryFlow/Resources/TestLink.xcstrings")
        #expect(catalogProblems(try Data(contentsOf: url)) == [])
        let root = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        let strings = root?["strings"] as? [String: Any] ?? [:]
        func value(_ key: String, _ lang: String) -> String? {
            let entry = (strings[key] as? [String: Any])?["localizations"] as? [String: Any]
            return ((entry?[lang] as? [String: Any])?["stringUnit"] as? [String: Any])?["value"] as? String
        }
        #expect(value("probe", "en") == "English")
        #expect(value("probe", "pt-BR") == "Português (Brasil)")
        #expect(value("Deploy test link", "pt-BR") == "Publicar link de teste")
        #expect(value("Building…", "pt-BR") == "Construindo…")
        #expect(value("Deleted", "pt-BR") == "Apagado")
        #expect(value("Try again", "pt-BR") == "Tentar de novo")
    }

    @Test("CF-632 every key the panel and the app model use is in TestLink.xcstrings", arguments: views + ["Sources/CherryFlow/AppModel+TestLink.swift"])
    func keysInCatalog(_ file: String) throws {
        let url = packageRoot.appendingPathComponent("Sources/CherryFlow/Resources/TestLink.xcstrings")
        let root = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        let keys = Set((root?["strings"] as? [String: Any] ?? [:]).keys)
        let text = try String(contentsOf: packageRoot.appendingPathComponent(file), encoding: .utf8)
        // Plain keys only: one with an interpolation is checked by its English format in the catalog review.
        let used = text.matches(of: #/(?:Text|Button|String)\((?:localized: )?"([^"\\]+)"(?:, tableName| table): "TestLink"/#).map { String($0.1) }
        #expect(!used.isEmpty)
        #expect(used.filter { !keys.contains($0) } == [])
    }
}
