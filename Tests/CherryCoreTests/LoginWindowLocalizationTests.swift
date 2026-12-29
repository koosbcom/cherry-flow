import Foundation
import Testing

// CF-577: the sign-in window's text goes through the LoginWindow table, and it never hands the sign-in to another app.
@Suite struct LoginWindowLocalizationTests {
    static let files = ["Sources/CherryFlow/LoginWindow.swift", "Sources/CherryCore/LoginWindowPlan.swift"]

    @Test("sem literais sem tradução", arguments: files)
    func noUntranslatedLiterals(_ file: String) throws {
        let lines = try sourceLines(file)
        let bare = unlocalizedLiterals(in: lines)
        #expect(bare == [], "\(bare.joined(separator: "\n"))")
        let english = untranslatedSentences(in: lines, allow: "LoginWindow")
        #expect(english == [], "\(english.joined(separator: "\n"))")
    }

    @Test("every LoginWindow key is in the catalog") func keysInCatalog() throws {
        let url = packageRoot.appendingPathComponent("Sources/CherryFlow/Resources/LoginWindow.xcstrings")
        let root = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        let keys = Set((root?["strings"] as? [String: Any] ?? [:]).keys)
        #expect(keys.contains("probe"))
        var missing: [String] = []
        for file in Self.files {
            let text = try sourceLines(file).joined(separator: "\n")
            let pattern = /(?:coreText|String\(localized:|Text)\(?\s*"((?:[^"\\]|\\.)*)",\s*(?:table|tableName): "LoginWindow"/
            for m in text.matches(of: pattern) where !keys.contains(String(m.1)) {
                missing.append("\(file): \(m.1)")
            }
        }
        #expect(missing == [])
    }

    @Test("the sign-in never opens the browser or the Terminal") func noSystemBrowser() throws {
        let text = try sourceLines("Sources/CherryFlow/LoginWindow.swift").joined(separator: "\n")
        #expect(!text.contains("NSWorkspace.shared.open"))
        #expect(!text.contains("/usr/bin/open"))
    }
}
