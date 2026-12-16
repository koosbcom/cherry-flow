import Foundation
import Testing

// CF-307: the credentials screen's labels and messages go through the Credentials table (or Common).
@Suite struct CredentialsLocalizationTests {
    static let files = [
        "Sources/CherryFlow/CredentialsView.swift",
        "Sources/CherryFlow/AppModel+Credentials16.swift",
        "Sources/CherryFlow/GroupEditSheet.swift",
    ]

    @Test("T6 localização: no SwiftUI literal misses its bundle", arguments: files)
    func noUnlocalizedLiterals(_ file: String) throws {
        let found = unlocalizedLiterals(in: try sourceLines(file))
        #expect(found == [], "\(found.joined(separator: "\n"))")
    }

    @Test("T6 localização: every English sentence is translated", arguments: files + ["Sources/CherryCore/CredentialsScreen.swift"])
    func noUntranslatedSentences(_ file: String) throws {
        let found = untranslatedSentences(in: try sourceLines(file), allow: "Credentials")
        #expect(found == [], "\(found.joined(separator: "\n"))")
    }

    /// Every key the screen asks the Credentials table for is in Credentials.xcstrings.
    @Test("T6 localização: every Credentials key is in the catalog") func keysInCatalog() throws {
        let url = packageRoot.appendingPathComponent("Sources/CherryFlow/Resources/Credentials.xcstrings")
        let root = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        let keys = Set((root?["strings"] as? [String: Any] ?? [:]).keys)
        var missing: [String] = []
        for file in Self.files + ["Sources/CherryCore/CredentialsScreen.swift"] {
            let text = try sourceLines(file).joined(separator: "\n")
            for m in text.matches(of: /(?:coreText|String\(localized:|Text)\(?\s*"((?:[^"\\]|\\.)*)",\s*(?:table|tableName): "Credentials"/) {
                let key = String(m.1).replacing(/\\\([^)]*\)/, with: "%@")
                if !keys.contains(key), !keys.contains(key.replacingOccurrences(of: "%@", with: "%lld")) { missing.append("\(file): \(key)") }
            }
        }
        #expect(missing == [])
    }

    @Test("T6 the value field is a SecureField and the app keeps the index at credentialIndexURL") func secureAndOnePath() throws {
        let view = try sourceLines("Sources/CherryFlow/CredentialsView.swift")
        #expect(view.filter { $0.contains("TextField(") }.count == 1)
        #expect(view.contains { $0.contains("SecureField(") })
        for file in ["Sources/CherryFlow/CredentialsView.swift", "Sources/CherryFlow/AppModel+Credentials16.swift"] {
            #expect(!(try sourceLines(file)).contains { $0.contains("credential-names.json") })
        }
        #expect(try sourceLines("Sources/CherryFlow/AppModel+Credentials16.swift").contains { $0.contains("credentialIndexURL(home:") })
    }
}
