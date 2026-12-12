import Foundation
import Testing

// CF-225: notifications and nudges (Notifier.swift, AppModel+Nudges9.swift) read from the Alerts table.

private let alertsFiles = ["Sources/CherryFlow/Notifier.swift", "Sources/CherryFlow/AppModel+Nudges9.swift"]

private func alertsCatalog() throws -> [String: Any] {
    let data = try Data(contentsOf: packageRoot.appendingPathComponent("Sources/CherryFlow/Resources/Alerts.xcstrings"))
    let root = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    return try #require(root["strings"] as? [String: Any])
}

@Suite struct AlertsLocalizationTests {
    @Test("CF-225 no SwiftUI literal in the alerts files misses its bundle") func noUnlocalizedLiterals() throws {
        for file in alertsFiles {
            #expect(unlocalizedLiterals(in: try sourceLines(file)).isEmpty, "\(file)")
        }
    }

    @Test("CF-225 no English sentence in the alerts files goes untranslated") func noUntranslatedSentences() throws {
        for file in alertsFiles {
            let found = untranslatedSentences(in: try sourceLines(file), allow: "Alerts")
            #expect(found.isEmpty, "\(file): \(found)")
        }
    }

    @Test("CF-225 Alerts.xcstrings is complete in pt-BR") func catalogComplete() throws {
        let data = try Data(contentsOf: packageRoot.appendingPathComponent("Sources/CherryFlow/Resources/Alerts.xcstrings"))
        #expect(catalogProblems(data).isEmpty)
    }

    @Test("CF-225 every plural key has one and other in English and pt-BR") func plurals() throws {
        let strings = try alertsCatalog()
        let plurals = ["%lld more tasks wait on it."]
        for key in plurals {
            let entry = try #require(strings[key] as? [String: Any], "\(key) is missing")
            let localizations = try #require(entry["localizations"] as? [String: Any])
            for language in ["en", "pt-BR"] {
                let forms = ((localizations[language] as? [String: Any])?["variations"] as? [String: Any])?["plural"] as? [String: Any]
                #expect(forms?["one"] != nil && forms?["other"] != nil, "\(key) \(language)")
            }
        }
    }

    @Test("CF-225 every coreText key in Watcher.swift and Nudges.swift is in Alerts.xcstrings") func coreKeysInCatalog() throws {
        let strings = try alertsCatalog()
        var keys: [String] = []
        for file in ["Sources/CherryCore/Watcher.swift", "Sources/CherryCore/Nudges.swift"] {
            keys += sourceLiterals(try sourceLines(file)).filter { $0.call == "coreText" && $0.argument == 0 && $0.label == nil }.map(\.text)
        }
        #expect(keys.count >= 15)
        for key in keys { #expect(strings[key] != nil, "\(key) is not in Alerts.xcstrings") }
    }
}
