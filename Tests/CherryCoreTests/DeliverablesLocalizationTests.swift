import Foundation
import Testing

// CF-220: the Deliverables screen and the explain views read their text from Deliverables.xcstrings, in English and pt-BR.
// The helpers come from LocalizationCatalogTests.swift; they read the sources as text, so this runs on Linux too.

@Suite struct DeliverablesLocalizationTests {
    static let files = ["Sources/CherryFlow/DeliverablesView.swift", "Sources/CherryFlow/ExplainViews.swift", "Sources/CherryCore/StageTimeline.swift"]

    /// Keys whose English was built by hand per count (`n == 1 ? "1 hour" : …`), in the views and in Deliverables.swift.
    static let pluralKeys = ["%lld cards have this feature.", "%lld new cards since you accepted it", "%lld new cards since it was ready", "%lld minutes", "%lld hours", "%lld days", "Unblocks %lld tasks"]

    static func catalog() throws -> [String: Any] {
        let url = packageRoot.appendingPathComponent("Sources/CherryFlow/Resources/Deliverables.xcstrings")
        let root = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        return root?["strings"] as? [String: Any] ?? [:]
    }

    @Test("CF-220 every SwiftUI literal in Deliverables and the explain views names a bundle") func noBareLiterals() throws {
        for file in Self.files {
            #expect(unlocalizedLiterals(in: try sourceLines(file)) == [], "\(file)")
        }
    }

    @Test("CF-220 every English sentence in Deliverables and the explain views is translated or machine-read") func noBareSentences() throws {
        for file in Self.files {
            #expect(untranslatedSentences(in: try sourceLines(file), allow: "Deliverables") == [], "\(file)")
        }
    }

    @Test("CF-220 the machine-read list gives a reason on every line") func allowlistHasReasons() throws {
        let url = packageRoot.appendingPathComponent("Tests/CherryCoreTests/Fixtures/machine-read/Deliverables.txt")
        #expect(parseMachineRead(try String(contentsOf: url, encoding: .utf8)).missingReason == [])
    }

    @Test("CF-220 Deliverables.xcstrings is complete in pt-BR and has the probe") func catalogComplete() throws {
        let url = packageRoot.appendingPathComponent("Sources/CherryFlow/Resources/Deliverables.xcstrings")
        #expect(catalogProblems(try Data(contentsOf: url)) == [])
        let probe = try Self.catalog()["probe"] as? [String: Any]
        let pt = ((probe?["localizations"] as? [String: Any])?["pt-BR"] as? [String: Any])?["stringUnit"] as? [String: Any]
        #expect(pt?["value"] as? String == "Português (Brasil)")
    }

    @Test("CF-220 each plural key has one and other in pt-BR and English", arguments: pluralKeys) func plural(_ key: String) throws {
        let entry = try Self.catalog()[key] as? [String: Any]
        for language in ["en", "pt-BR"] {
            let loc = (entry?["localizations"] as? [String: Any])?[language] as? [String: Any]
            let forms = (loc?["variations"] as? [String: Any])?["plural"] as? [String: Any]
            #expect(forms?["one"] != nil, "\(key) has no \(language) one form")
            #expect(forms?["other"] != nil, "\(key) has no \(language) other form")
        }
    }

    @Test("CF-220 every key the sources use is in the catalog") func keysExist() throws {
        let keys = Set(try Self.catalog().keys)
        var used: [String] = []
        for file in Self.files {
            for literal in sourceLiterals(try sourceLines(file)) where literal.argument == 0 && literal.label == nil || literal.label == "localized" {
                guard literal.whole, literal.callHasBundle, let call = literal.call,
                      call == "String" || swiftUIKeyCalls.contains(call) else { continue }
                used.append(literal.text)
            }
        }
        // Interpolations are `\(…)` in the source; the catalog holds them as %@ or %lld, so compare with both blanked.
        func blank(_ s: String) -> String {
            s.replacingOccurrences(of: #"%(?:\d+\$)?(?:lld|@)"#, with: "•", options: .regularExpression)
                .replacingOccurrences(of: #"\\\(\)"#, with: "•", options: .regularExpression)
                .replacingOccurrences(of: #"\u{2026}"#, with: "\u{2026}").replacingOccurrences(of: #"\""#, with: "\"")
        }
        let blanked = Set(keys.map(blank))
        let missing = used.filter { !blanked.contains(blank($0)) && !Self.commonKeys.contains($0) }
        #expect(missing == [], "keys used but not in Deliverables.xcstrings")
    }

    @Test("CF-589 every coreText key of the stage timeline is in Deliverables.xcstrings, in pt-BR") func timelineKeys() throws {
        let strings = try Self.catalog()
        let keys = sourceLiterals(try sourceLines("Sources/CherryCore/StageTimeline.swift"))
            .filter { $0.call == "coreText" && $0.argument == 0 && $0.label == nil }.map(\.text)
        #expect(keys.count >= 10)
        for key in keys {
            let pt = (((strings[key] as? [String: Any])?["localizations"] as? [String: Any])?["pt-BR"] as? [String: Any])?["stringUnit"] as? [String: Any]
            #expect(pt?["value"] as? String != nil, "\(key) is not in Deliverables.xcstrings in pt-BR")
        }
    }

    /// Shared words looked up in Common.xcstrings, not Deliverables.
    static let commonKeys: Set<String> = ["Cancel", "Save"]
}
