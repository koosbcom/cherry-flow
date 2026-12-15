import Foundation
import Testing

// CF-224: New feature and the plan review read their text from Feature.xcstrings, in English and pt-BR.
// The helpers come from LocalizationCatalogTests.swift; they read the sources as text, so this runs on Linux too.

@Suite struct FeatureLocalizationTests {
    static let files = ["Sources/CherryFlow/FeatureFlowView.swift", "Sources/CherryFlow/PlanReviewView.swift"]

    /// Keys whose English was built by hand per count (`n == 1 ? "1 draft" : …`) or whose Portuguese needs one/other forms.
    static let pluralKeys = [
        "%lld drafts",
        "Plan a new feature (⌘N). Its menu has the %lld drafts in progress.",
        "%lld files for the helpers",
        "%lld files",
        "Take the %lld chosen",
        "from %lld past cards",
        "Research, %lld notes",
        "%lld cards in To Do",
        "%lld cards drafted",
        "%lld problems",
    ]

    static func feature() throws -> [String: Any] {
        let url = packageRoot.appendingPathComponent("Sources/CherryFlow/Resources/Feature.xcstrings")
        let root = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        return root?["strings"] as? [String: Any] ?? [:]
    }

    @Test("CF-224 every SwiftUI literal in the flow and the review names the Feature bundle") func noBareLiterals() throws {
        for file in Self.files {
            #expect(unlocalizedLiterals(in: try sourceLines(file)) == [], "\(file)")
        }
    }

    @Test("CF-224 every English sentence in the flow and the review is translated or machine-read") func noBareSentences() throws {
        for file in Self.files {
            #expect(untranslatedSentences(in: try sourceLines(file), allow: "Feature") == [], "\(file)")
        }
    }

    @Test("CF-224 Feature.xcstrings is complete in pt-BR and has the probe") func catalogComplete() throws {
        let url = packageRoot.appendingPathComponent("Sources/CherryFlow/Resources/Feature.xcstrings")
        #expect(catalogProblems(try Data(contentsOf: url)) == [])
        let probe = try Self.feature()["probe"] as? [String: Any]
        let pt = ((probe?["localizations"] as? [String: Any])?["pt-BR"] as? [String: Any])?["stringUnit"] as? [String: Any]
        #expect(pt?["value"] as? String == "Português (Brasil)")
    }

    @Test("CF-224 each plural key has one and other in en and pt-BR", arguments: pluralKeys) func plural(_ key: String) throws {
        let entry = try Self.feature()[key] as? [String: Any]
        for language in ["en", "pt-BR"] {
            let loc = (entry?["localizations"] as? [String: Any])?[language] as? [String: Any]
            let forms = (loc?["variations"] as? [String: Any])?["plural"] as? [String: Any]
            #expect(forms?["one"] != nil, "\(key) has no \(language) one form")
            #expect(forms?["other"] != nil, "\(key) has no \(language) other form")
        }
    }

    @Test("CF-224 the files help keeps its old English at 0 as a zero form") func filesZero() throws {
        let entry = try Self.feature()["%lld files for the helpers"] as? [String: Any]
        func zero(_ language: String) -> String? {
            let loc = (entry?["localizations"] as? [String: Any])?[language] as? [String: Any]
            let forms = (loc?["variations"] as? [String: Any])?["plural"] as? [String: Any]
            return ((forms?["zero"] as? [String: Any])?["stringUnit"] as? [String: Any])?["value"] as? String
        }
        #expect(zero("en") == "Files for the helpers")
        #expect(zero("pt-BR") == "Arquivos para os ajudantes")
    }

    @Test("CF-224 every key the sources use is in the catalog") func keysExist() throws {
        let keys = Set(try Self.feature().keys)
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
                .replacingOccurrences(of: "%%", with: "%").replacingOccurrences(of: #"\""#, with: "\"")
        }
        let blanked = Set(keys.map(blank))
        let missing = used.filter { !blanked.contains(blank($0)) && !Self.commonKeys.contains($0) && !Self.singlePRKeys.contains($0) }
        #expect(missing == [], "keys used but not in Feature.xcstrings")
        // CF-276: the exempted keys are looked up in SinglePR, and that catalog has them.
        let flow = try sourceLines("Sources/CherryFlow/FeatureFlowView.swift").joined(separator: "\n")
        let singlePR = try catalogStrings()["SinglePR"] ?? [:]
        for key in Self.singlePRKeys {
            #expect(flow.contains("Text(\"\(key)\", tableName: \"SinglePR\", bundle: .cherry)"), "\(key) is not read from SinglePR")
            #expect(singlePR[key] != nil, "\(key) is not in SinglePR.xcstrings")
        }
    }

    /// CF-276: the single PR toggle's label, looked up in SinglePR.xcstrings, not Feature.
    static let singlePRKeys: Set<String> = ["Single PR"]

    /// Shared words looked up in Common.xcstrings, not Feature.
    static let commonKeys: Set<String> = ["Close"]
}
