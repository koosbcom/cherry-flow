import Foundation
import Testing

// CF-226: every message AppModel.swift and Services.swift show goes through the AppMessages table (or Common).
// Text written to cards, threads, prompts, logs or the dispatcher stays English and is listed in
// Fixtures/machine-read/AppMessages.txt with its reason.
@Suite struct AppMessagesLocalizationTests {
    static let files = ["Sources/CherryFlow/AppModel.swift", "Sources/CherryFlow/Services.swift", "Sources/CherryFlow/AppModel+RiskSinglePR16.swift"]

    @Test("CF-226 no SwiftUI literal in AppModel.swift or Services.swift misses its bundle", arguments: files)
    func noUnlocalizedLiterals(_ file: String) throws {
        let found = unlocalizedLiterals(in: try sourceLines(file))
        #expect(found == [], "\(found.joined(separator: "\n"))")
    }

    @Test("CF-226 every English sentence in AppModel.swift and Services.swift is translated or machine-read", arguments: files)
    func noUntranslatedSentences(_ file: String) throws {
        let found = untranslatedSentences(in: try sourceLines(file), allow: "AppMessages")
        #expect(found == [], "\(found.joined(separator: "\n"))")
    }

    @Test("CF-226 every AppMessages.txt line carries a reason") func allowlistHasReasons() throws {
        let file = packageRoot.appendingPathComponent("Tests/CherryCoreTests/Fixtures/machine-read/AppMessages.txt")
        #expect(parseMachineRead(try String(contentsOf: file, encoding: .utf8)).missingReason == [])
    }

    /// Counts that used to be built by hand (`n == 1 ? "1 card" : "\(n) cards"`), and counts that only Portuguese inflects.
    static let pluralKeys = [
        "%lld questions could not be read",
        "%@, %lld cards",
        "%@ deleted: %lld cards moved to Discarded",
        "Sample board: %@ would be deleted, %lld cards discarded",
        "Created %lld cards in To Do",
        "Sent to all %lld tasks.",
    ]

    static func catalog() throws -> [String: Any] {
        let url = packageRoot.appendingPathComponent("Sources/CherryFlow/Resources/AppMessages.xcstrings")
        let root = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        return root?["strings"] as? [String: Any] ?? [:]
    }

    static func plural(_ key: String, _ language: String) throws -> [String: Any]? {
        let entry = try catalog()[key] as? [String: Any]
        let localization = (entry?["localizations"] as? [String: Any])?[language] as? [String: Any]
        return (localization?["variations"] as? [String: Any])?["plural"] as? [String: Any]
    }

    @Test("CF-226 each plural key has one and other in pt-BR, and zero reads plural", arguments: pluralKeys)
    func pluralInPortuguese(_ key: String) throws {
        let forms = try #require(try Self.plural(key, "pt-BR"))
        #expect(forms["one"] != nil)
        #expect(forms["other"] != nil)
        // CLDR puts 0 in Portuguese "one"; a zero form keeps "0 cartões" plural.
        func value(_ form: String) -> String? { ((forms[form] as? [String: Any])?["stringUnit"] as? [String: Any])?["value"] as? String }
        #expect(value("zero") == value("other"))
    }

    @Test("CF-226 hand-built English plurals keep their singular as an English one form") func englishSingulars() throws {
        for key in Self.pluralKeys.prefix(4) {
            let forms = try #require(try Self.plural(key, "en"), "\(key)")
            #expect(forms["one"] != nil && forms["other"] != nil, "\(key)")
        }
    }
}
