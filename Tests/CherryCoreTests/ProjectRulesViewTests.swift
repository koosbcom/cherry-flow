import CherryCore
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

    /// The switches, in order, each with its label and its line of explanation.
    static let switches: [(label: String, line: String)] = [
        ("Publish a GitHub release on every merge into the base branch, also merges made outside the app.",
         "The release is made with your gh login, so it starts every workflow of the repo that runs on release."),
        ("Auto-merge",
         "Turns on auto-merge in every repo of this project, with today's rule (two-way, small, every check green) and the owner's locks. You can still turn one repo off in Settings."),
        ("Feature branch auto-merge",
         "Merges PRs with green required checks when the base is outside main and the repo's default branch."),
        ("Refactor after each delivery",
         "When a delivery ends, an agent creates and dispatches one card that improves only the code that delivery changed."),
        ("Lint required",
         "A card is ready only with the repo's lint green. A repo without lint gets a card to set one up."),
        ("Operator answers technical decisions",
         "Answers technical questions on cards with evidence. Decisions that are yours come to Decisions with a recommendation."),
    ]

    @Test("AC2 Rules… shows every rule switch in order with its description")
    func ruleSwitches() throws {
        let text = try sourceLines("Sources/CherryFlow/ProjectRulesSheet.swift").joined(separator: "\n")
        #expect(text.matches(of: /Toggle\(isOn:/).count == Self.switches.count)
        var last = text.startIndex
        for s in Self.switches {
            for key in [s.label, s.line] {
                let call = "Text(\"\(key)\", tableName: \"ProjectRules\""
                guard let at = text.range(of: call, range: last..<text.endIndex) else {
                    Issue.record("missing or out of order: \(key)"); continue
                }
                last = at.upperBound
            }
        }
        #expect(!text.contains("Publish a GitHub release when work merges"))
    }

    @Test("CF-469 the switches' sentences are translated and in the golden English copy")
    func switchSentencesInCatalogs() throws {
        let url = packageRoot.appendingPathComponent("Sources/CherryFlow/Resources/ProjectRules.xcstrings")
        let strings = (try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])?["strings"] as? [String: Any] ?? [:]
        let golden = (try JSONSerialization.jsonObject(with: Data(contentsOf: packageRoot.appendingPathComponent(
            "Tests/CherryCoreTests/Fixtures/catalog-en.json"))) as? [String: [String: [String: String]]])?["ProjectRules"] ?? [:]
        for key in Self.switches.dropFirst().flatMap({ [$0.label, $0.line] }) + [Self.switches[0].label] {
            let pt = ((((strings[key] as? [String: Any])?["localizations"] as? [String: Any])?["pt-BR"] as? [String: Any])?["stringUnit"]
                as? [String: Any])
            #expect(pt?["state"] as? String == "translated", "\(key)")
            #expect(golden[key] == ["-": key], "\(key)")
        }
        #expect(strings["Publish a GitHub release when work merges"] == nil)
    }

    @Test("ProjectRules table has en and pt-BR for the Operator rule")
    func operatorRuleTranslated() throws {
        let url = packageRoot.appendingPathComponent("Sources/CherryFlow/Resources/ProjectRules.xcstrings")
        let strings = (try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])?["strings"] as? [String: Any] ?? [:]
        let expected = [
            "Operator answers technical decisions": "O Operator responde decisões técnicas",
            "Answers technical questions on cards with evidence. Decisions that are yours come to Decisions with a recommendation.":
                "Responde as perguntas técnicas dos cards com provas. As decisões que são suas chegam em Decisões com recomendação.",
        ]
        for (key, pt) in expected {
            let localizations = (strings[key] as? [String: Any])?["localizations"] as? [String: Any]
            func unit(_ language: String) -> [String: Any]? {
                (localizations?[language] as? [String: Any])?["stringUnit"] as? [String: Any]
            }
            #expect(unit("en")?["value"] as? String == key, "\(key)")
            #expect(unit("en")?["state"] as? String == "translated", "\(key)")
            #expect(unit("pt-BR")?["value"] as? String == pt, "\(key)")
            #expect(unit("pt-BR")?["state"] as? String == "translated", "\(key)")
        }
    }

    @Test("CF-469 saving tells auto-merge, then lint, what changed, each from its own file")
    func saveDispatches() throws {
        let save = try sourceLines("Sources/CherryFlow/AppModel+ProjectRules.swift").joined(separator: "\n")
        let auto = try #require(save.range(of: "autoMergeRuleChanged(project:"))
        let lint = try #require(save.range(of: "lintRuleChanged(project:"))
        #expect(auto.lowerBound < lint.lowerBound)
        let autoFile = try sourceLines("Sources/CherryFlow/AppModel+AutoMergeRule.swift").joined(separator: "\n")
        let lintFile = try sourceLines("Sources/CherryFlow/AppModel+LintRule.swift").joined(separator: "\n")
        #expect(autoFile.contains("func autoMergeRuleChanged(project: String, old: ProjectRules?, new: ProjectRules?)"))
        #expect(lintFile.contains("func lintRuleChanged(project: String, old: ProjectRules?, new: ProjectRules?)"))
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

/// CF-413 F1: the rules file follows the spelling the sidebar shows, as the app's `reconcileRulesKey` and `dropRules` do it.
@Suite struct ProjectRulesKeyTests {
    /// A fresh rules file holding `rules`, in its own temporary folder.
    private func file(_ rules: [String: String]) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("rules-keys-\(UUID().uuidString)/project-rules.json")
        try ProjectRulesBook(rules: rules.mapValues { ProjectRules(text: $0) }).save(url: url)
        return url
    }

    /// What `reconcileRulesKey` does on open.
    private func reconcile(_ url: URL, shown: String) throws {
        guard let key = projectRulesKeyToMatch(ProjectRulesBook.load(url: url), shown: shown) else { return }
        try moveProjectRules(url: url, from: key, to: shown)
    }

    private func texts(_ url: URL) -> [String: String] { ProjectRulesBook.load(url: url).rules.mapValues(\.text) }

    @Test("rules under another spelling move to the name the sidebar shows") func movesToShown() throws {
        let url = try file(["garden": "Keep the beds watered", "Shop": "Ship on Fridays"])
        try reconcile(url, shown: "Garden")
        #expect(texts(url) == ["Garden": "Keep the beds watered", "Shop": "Ship on Fridays"])
    }

    @Test("with both spellings in the file nothing changes") func bothSpellings() throws {
        let url = try file(["Garden": "Keep the beds watered", "garden": "Water at dawn"])
        try reconcile(url, shown: "Garden")
        #expect(texts(url) == ["Garden": "Keep the beds watered", "garden": "Water at dawn"])
        // Shown under a third spelling, two keys match: still nothing moves.
        try reconcile(url, shown: "GARDEN")
        #expect(texts(url) == ["Garden": "Keep the beds watered", "garden": "Water at dawn"])
    }

    @Test("with no matching key nothing changes") func noMatch() throws {
        let url = try file(["Shop": "Ship on Fridays"])
        try reconcile(url, shown: "Garden")
        #expect(texts(url) == ["Shop": "Ship on Fridays"])
        #expect(projectRulesKeyToMatch(ProjectRulesBook.load(url: url), shown: "Shop") == nil)
    }

    @Test("a rename finds rules under another spelling and moves them to the typed name") func renameFindsSpelling() throws {
        // Garden → Orchard → garden left them under `garden` while the row shows `Garden`; then Garden → Shed, with no open between.
        let url = try file(["garden": "Keep the beds watered", "Shop": "Ship on Fridays"])
        let old = "Garden", new = "Shed"
        let source = projectRulesKeyToMatch(ProjectRulesBook.load(url: url), shown: old) ?? old
        try moveProjectRules(url: url, from: source, to: new)
        #expect(texts(url) == ["Shed": "Keep the beds watered", "Shop": "Ship on Fridays"])
        // An exact key wins over another spelling.
        let both = try file(["Garden": "Keep the beds watered", "garden": "Water at dawn"])
        let exact = projectRulesKeyToMatch(ProjectRulesBook.load(url: both), shown: old) ?? old
        try moveProjectRules(url: both, from: exact, to: new)
        #expect(texts(both) == ["Shed": "Keep the beds watered", "garden": "Water at dawn"])
    }

    @Test("a delete drops every spelling of the project") func deleteDropsBoth() throws {
        let url = try file(["Garden": "Keep the beds watered", "garden": "Water at dawn", "Shop": "Ship on Fridays"])
        let keys = projectRulesKeysToDrop(ProjectRulesBook.load(url: url), project: "Garden")
        #expect(keys == ["Garden", "garden"])
        for key in keys { try dropProjectRules(url: url, project: key) }
        #expect(texts(url) == ["Shop": "Ship on Fridays"])
    }
}
