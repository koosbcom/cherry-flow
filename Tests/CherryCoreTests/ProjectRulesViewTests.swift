import Foundation
import Testing

// CF-413: the hover card and the Rules… sheet in the app. Their text goes through the ProjectRules table (or Common,
// Credentials), and the table holds every key the CherryCore side of the feature asks for (D1 CF-405, D4 CF-409, D10 CF-410).
@Suite struct ProjectRulesViewTests {
    /// The files this card adds, and RootView.swift, which carries its new lines (the row's card and the sheet).
    static let files = [
        "Sources/CherryFlow/ProjectRulesSheet.swift",
        "Sources/CherryFlow/AppModel+ProjectRules.swift",
        "Sources/CherryFlow/GroupEditSheet.swift",
        "Sources/CherryFlow/RootView.swift",
    ]

    /// Where D1, D4 and D10 call `coreText(…, table: "ProjectRules")`.
    static let coreFiles = [
        "Sources/CherryCore/ProjectRules.swift",
        "Sources/CherryCore/ProjectHoverCard.swift",
        "Sources/CherryCore/ProjectRulesScreen.swift",
    ]

    @Test("project rules views have no unlocalized literals", arguments: files)
    func noUnlocalizedLiterals(_ file: String) throws {
        let found = unlocalizedLiterals(in: try sourceLines(file))
        #expect(found == [], "\(found.joined(separator: "\n"))")
    }

    @Test("project rules views have no untranslated sentences", arguments: files)
    func noUntranslatedSentences(_ file: String) throws {
        let found = untranslatedSentences(in: try sourceLines(file), allow: "ProjectRules")
        #expect(found == [], "\(found.joined(separator: "\n"))")
    }

    @Test("ProjectRules table carries probe and every coreText key of D1, D4 and D10")
    func tableKeys() throws {
        let keys = try Self.tableKeys()
        #expect(keys.contains("probe"))
        let core = try Self.asked(in: Self.coreFiles, call: /coreText\(\s*"((?:[^"\\]|\\.)*)",\s*table: "ProjectRules"/)
        // D1 and D4 give the hover card's lines, D10 the sheet's problems: none may be missing from the count.
        #expect(core.count >= 7)
        #expect(core.filter { !keys.contains($0.key) }.map { "\($0.file): \($0.key)" } == [])
    }

    @Test("every key the app's views ask the ProjectRules table for is in it")
    func viewKeys() throws {
        let keys = try Self.tableKeys()
        let asked = try Self.asked(in: Self.files, call: /(?:String\(localized:|Text\()\s*"((?:[^"\\]|\\.)*)",\s*(?:table|tableName): "ProjectRules"/)
        #expect(asked.count >= 10)
        #expect(asked.filter { !keys.contains($0.key) }.map { "\($0.file): \($0.key)" } == [])
    }

    private static func tableKeys() throws -> Set<String> {
        let url = packageRoot.appendingPathComponent("Sources/CherryFlow/Resources/ProjectRules.xcstrings")
        let root = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        return Set((root?["strings"] as? [String: Any] ?? [:]).keys)
    }

    /// The keys a set of files asks for, an interpolation read as `%@`, with the file that asks.
    private static func asked(in files: [String], call: Regex<(Substring, Substring)>) throws -> [(file: String, key: String)] {
        var out: [(file: String, key: String)] = []
        for file in files {
            let text = try sourceLines(file).joined(separator: "\n")
            for m in text.matches(of: call) {
                // The character limit is an Int, so its key reads %lld; every other interpolation here is a String.
                let key = String(m.1).replacing("\\(projectRulesLimit)", with: "%lld")
                out.append((file, key.replacing(/\\\([^)]*\)/, with: "%@")))
            }
        }
        return out
    }
}
