import Foundation
import Testing

// CF-222: every label and message of the Settings window (and the model code behind it) goes through the Settings table
// (or Common). Text that stays English is listed in Fixtures/machine-read/Settings.txt with its reason.
@Suite struct SettingsLocalizationTests {
    static let files = [
        "Sources/CherryFlow/SettingsView.swift",
        "Sources/CherryFlow/AppModel+Settings9.swift",
        "Sources/CherryFlow/AppModel+SettingsUI9.swift",
        "Sources/CherryFlow/AppModel+Vaults9.swift",
        "Sources/CherryFlow/AppModel+Models9.swift",
    ]

    @Test("CF-222 no SwiftUI literal in the Settings files misses its bundle", arguments: files)
    func noUnlocalizedLiterals(_ file: String) throws {
        let found = unlocalizedLiterals(in: try sourceLines(file))
        #expect(found == [], "\(found.joined(separator: "\n"))")
    }

    @Test("CF-222 every English sentence in the Settings files is translated or machine-read", arguments: files)
    func noUntranslatedSentences(_ file: String) throws {
        let found = untranslatedSentences(in: try sourceLines(file), allow: "Settings")
        #expect(found == [], "\(found.joined(separator: "\n"))")
    }

    @Test("CF-222 every Settings.txt line carries a reason") func allowlistHasReasons() throws {
        let file = packageRoot.appendingPathComponent("Tests/CherryCoreTests/Fixtures/machine-read/Settings.txt")
        #expect(parseMachineRead(try String(contentsOf: file, encoding: .utf8)).missingReason == [])
    }

    /// Counts that used to be built by hand (`n == 1 ? "1 fallback" : "\(n) fallbacks"`), and counts that only Portuguese inflects.
    static let pluralKeys = [
        "%lld fallbacks",
        "%lld days",
    ]

    static func catalog() throws -> [String: Any] {
        let url = packageRoot.appendingPathComponent("Sources/CherryFlow/Resources/Settings.xcstrings")
        let root = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        return root?["strings"] as? [String: Any] ?? [:]
    }

    static func plural(_ key: String, _ language: String) throws -> [String: Any]? {
        let entry = try catalog()[key] as? [String: Any]
        let localization = (entry?["localizations"] as? [String: Any])?[language] as? [String: Any]
        return (localization?["variations"] as? [String: Any])?["plural"] as? [String: Any]
    }

    @Test("CF-222 each plural key has one and other in pt-BR, and zero reads plural", arguments: pluralKeys)
    func pluralInPortuguese(_ key: String) throws {
        let forms = try #require(try Self.plural(key, "pt-BR"))
        #expect(forms["one"] != nil)
        #expect(forms["other"] != nil)
        // CLDR puts 0 in Portuguese "one"; a zero form keeps "0 dias" plural.
        func value(_ form: String) -> String? { ((forms[form] as? [String: Any])?["stringUnit"] as? [String: Any])?["value"] as? String }
        #expect(value("zero") == value("other"))
    }

    @Test("CF-222 English plurals keep today's singular as an English one form") func englishSingulars() throws {
        func value(_ forms: [String: Any], _ form: String) -> String? {
            ((forms[form] as? [String: Any])?["stringUnit"] as? [String: Any])?["value"] as? String
        }
        let fallbacks = try #require(try Self.plural("%lld fallbacks", "en"))
        #expect(value(fallbacks, "one") == "%lld fallback")
        #expect(value(fallbacks, "other") == "%lld fallbacks")
        #expect(try Self.plural("%lld days", "en") == nil) // today's text reads "1 days" too: English stays exactly as it was
    }

    @Test("CF-222 the Settings tab titles are in the table") func tabTitles() throws {
        let keys = try Self.catalog()
        for title in ["General", "Models", "Projects", "Dispatcher", "Advanced"] { #expect(keys[title] != nil, "\(title)") }
    }
}
