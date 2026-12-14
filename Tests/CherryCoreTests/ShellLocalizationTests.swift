import Foundation
import Testing

// CF-219: the Overview, Board, sidebar, menu bar panel and app menus show no English the Shell table doesn't translate.
let shellFiles = [
    "Sources/CherryFlow/OverviewView.swift",
    "Sources/CherryFlow/BoardView.swift",
    "Sources/CherryFlow/RootView.swift",
    "Sources/CherryFlow/MenuPanel.swift",
    "Sources/CherryFlow/CherryFlowApp.swift",
    "Sources/CherryFlow/Theme.swift",
    "Sources/CherryFlow/GroupEditSheet.swift",
]

@Suite struct ShellLocalizationTests {
    @Test("CF-219 every SwiftUI literal in the shell files names the Shell bundle", arguments: shellFiles)
    func noUnlocalizedLiterals(_ file: String) throws {
        #expect(unlocalizedLiterals(in: try sourceLines(file)) == [])
    }

    @Test("CF-219 every English sentence in the shell files is translated or machine-read", arguments: shellFiles)
    func noUntranslatedSentences(_ file: String) throws {
        #expect(untranslatedSentences(in: try sourceLines(file), allow: "Shell") == [])
    }
}

@Suite struct ShellPluralTests {
    static let pluralKeys = [
        "%lld decisions need you",
        "Answering them frees %lld more tasks.",
        "From %lld finished tasks",
        "%lld tasks are stuck",
        "%lld cards are being worked on now. Their agents stop when the cards are discarded.",
        "%lld cards",
        "%lld open cards go to Discarded. You can move any of them back from there.",
        "%lld deliverables not yet accepted are deleted. Accepted ones stay.",
        "%lld reviews",
        "%lld asks to you",
        "%lld findings: %lld of them settled, %lld open",
    ]

    static func plural(_ key: String, _ language: String) throws -> [String: Any]? {
        let url = packageRoot.appendingPathComponent("Sources/CherryFlow/Resources/Shell.xcstrings")
        let root = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        let entry = (root?["strings"] as? [String: Any])?[key] as? [String: Any]
        let local = (entry?["localizations"] as? [String: Any])?[language] as? [String: Any]
        return (local?["variations"] as? [String: Any])?["plural"] as? [String: Any]
    }

    @Test("CF-219 each plural key has one and other in English and pt-BR", arguments: pluralKeys)
    func oneAndOther(_ key: String) throws {
        for language in ["en", "pt-BR"] {
            let forms = try Self.plural(key, language)
            #expect(forms?["one"] != nil && forms?["other"] != nil, "\(language): \(key)")
        }
    }

    @Test("CF-219 the review-loop line picks “achado resolvido” or “achados resolvidos” by the total; English keeps “findings”")
    func findingsSettled() throws {
        func value(_ language: String, _ form: String) throws -> String? {
            ((try Self.plural("%lld findings: %lld of them settled, %lld open", language)?[form] as? [String: Any])?["stringUnit"] as? [String: Any])?["value"] as? String
        }
        #expect(try value("pt-BR", "one") == "%2$lld de %1$lld achado resolvido, %3$lld em aberto")
        #expect(try value("pt-BR", "other") == "%2$lld de %1$lld achados resolvidos, %3$lld em aberto")
        #expect(try value("en", "one") == "%2$lld of %1$lld findings settled, %3$lld open")
        #expect(try value("en", "other") == "%2$lld of %1$lld findings settled, %3$lld open")
    }

    @Test("CF-219 a count that can be 0 spells zero out in both languages, for regions where 0 is “one”") func zero() throws {
        for (language, value) in [("en", "%lld cards"), ("pt-BR", "%lld cartões")] {
            let zero = try Self.plural("%lld cards", language)?["zero"] as? [String: Any]
            #expect((zero?["stringUnit"] as? [String: Any])?["value"] as? String == value, "\(language)")
        }
    }
}
