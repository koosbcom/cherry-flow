import Foundation
import Testing

// CF-223: the Add project… window and its messages show no English the AddProject table doesn't translate.
let addProjectFiles = [
    "Sources/CherryFlow/AddProjectView.swift",
    "Sources/CherryFlow/AppModel+AddProject10.swift",
    "Sources/CherryFlow/AppModel+AddProjectUI10.swift",
]

@Suite struct AddProjectLocalizationTests {
    @Test("CF-223 every SwiftUI literal in the Add project files names the AddProject bundle", arguments: addProjectFiles)
    func noUnlocalizedLiterals(_ file: String) throws {
        #expect(unlocalizedLiterals(in: try sourceLines(file)) == [])
    }

    @Test("CF-223 every English sentence in the Add project files is translated or machine-read", arguments: addProjectFiles)
    func noUntranslatedSentences(_ file: String) throws {
        #expect(untranslatedSentences(in: try sourceLines(file), allow: "AddProject") == [])
    }

    @Test("CF-223 every machine-read line carries a reason") func allowlistHasReasons() throws {
        let file = packageRoot.appendingPathComponent("Tests/CherryCoreTests/Fixtures/machine-read/AddProject.txt")
        #expect(parseMachineRead(try String(contentsOf: file, encoding: .utf8)).missingReason == [])
    }
}

@Suite struct AddProjectPluralTests {
    static let pluralKeys = [
        "%lld repos",
        "%lld cards on the board",
        "%lld things to fix",
        "%lld problems to fix before locking",
        "Created %lld onboarding cards in To Do.",
        "Created %lld onboarding cards in To Do; the others were already there.",
        "%lld waiting cards of this project become buildable.",
    ]

    static func plural(_ key: String, _ language: String) throws -> [String: Any]? {
        let url = packageRoot.appendingPathComponent("Sources/CherryFlow/Resources/AddProject.xcstrings")
        let root = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        let entry = (root?["strings"] as? [String: Any])?[key] as? [String: Any]
        let local = (entry?["localizations"] as? [String: Any])?[language] as? [String: Any]
        return (local?["variations"] as? [String: Any])?["plural"] as? [String: Any]
    }

    static func value(_ key: String, _ language: String, _ form: String) throws -> String? {
        ((try plural(key, language)?[form] as? [String: Any])?["stringUnit"] as? [String: Any])?["value"] as? String
    }

    @Test("CF-223 each plural key has one and other in English and pt-BR", arguments: pluralKeys)
    func oneAndOther(_ key: String) throws {
        for language in ["en", "pt-BR"] {
            let forms = try Self.plural(key, language)
            #expect(forms?["one"] != nil && forms?["other"] != nil, "\(language): \(key)")
        }
    }

    @Test("CF-223 English keeps today's singular and plural words") func englishForms() throws {
        #expect(try Self.value("%lld repos", "en", "one") == "%lld repo")
        #expect(try Self.value("%lld repos", "en", "other") == "%lld repos")
        #expect(try Self.value("%lld cards on the board", "en", "one") == "%lld card on the board")
        #expect(try Self.value("%lld things to fix", "en", "one") == "%lld thing to fix")
        #expect(try Self.value("%lld problems to fix before locking", "en", "one") == "%lld problem to fix before locking")
        #expect(try Self.value("%lld waiting cards of this project become buildable.", "en", "one") == "%lld waiting card of this project becomes buildable.")
        #expect(try Self.value("Created %lld onboarding cards in To Do.", "en", "one") == "Created %lld onboarding card in To Do.")
        // Today's English says "cards" here for any count, 0 and 1 included.
        let partly = "Created %lld onboarding cards in To Do; the others were already there."
        #expect(try Self.value(partly, "en", "one") == partly)
    }

    @Test("CF-223 a count that can be 0 spells zero out in pt-BR, where CLDR counts 0 as “one”") func zero() throws {
        let partly = "Created %lld onboarding cards in To Do; the others were already there."
        #expect(try Self.value(partly, "pt-BR", "zero") == "%lld cartões de onboarding criados em A fazer; os outros já estavam lá.")
        #expect(try Self.value(partly, "en", "zero") == partly)
    }
}
