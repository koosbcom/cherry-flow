import Foundation
import Testing
@testable import CherryCore

// CF-422 (T8): the Add repo… sheet, its glue and its core texts show no English the AddRepo table doesn't translate.
let addRepoFiles = [
    "Sources/CherryFlow/AddRepoSheet.swift",
    "Sources/CherryFlow/AppModel+AddRepo.swift",
]

@Suite struct AddRepoLocalizationTests {
    @Test("T8 every SwiftUI literal in the Add repo files names a bundle", arguments: addRepoFiles)
    func noUnlocalizedLiterals(_ file: String) throws {
        #expect(unlocalizedLiterals(in: try sourceLines(file)) == [])
    }

    @Test("T8 every English sentence in the Add repo files is translated or machine-read", arguments: addRepoFiles)
    func noUntranslatedSentences(_ file: String) throws {
        #expect(untranslatedSentences(in: try sourceLines(file), allow: "AddRepo") == [])
    }

    @Test("T8 every machine-read line carries a reason") func allowlistHasReasons() throws {
        let file = packageRoot.appendingPathComponent("Tests/CherryCoreTests/Fixtures/machine-read/AddRepo.txt")
        #expect(parseMachineRead(try String(contentsOf: file, encoding: .utf8)).missingReason == [])
    }

    @Test("T8 the core texts of Add repo go through coreText") func coreTexts() {
        let shown = withCoreText({ key, table in table == "AddRepo" ? "PT:" + key : key }) {
            [RepoSource.config.label, RepoSource.added.label, RepoSource.cards.label]
                + [AddRepoGate.sample, .stopped, .unregistered].compactMap { addRepoRefusal($0, project: "Orchard") }
        }
        #expect(shown.count == 6 && shown.allSatisfy { $0.hasPrefix("PT:") }, "\(shown)")
    }

    @Test("T8 every AddRepo key the code uses is in the catalog") func keysInCatalog() throws {
        let url = packageRoot.appendingPathComponent("Sources/CherryFlow/Resources/AddRepo.xcstrings")
        let root = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        let keys = Set(((root?["strings"] as? [String: Any]) ?? [:]).keys)
        let asked = AskedKeys()
        _ = withCoreText({ key, table in asked.add(key, table); return key }) {
            [RepoSource.config.label, RepoSource.added.label, RepoSource.cards.label]
                + [AddRepoGate.sample, .stopped, .unregistered].compactMap { addRepoRefusal($0, project: "Orchard") }
        }
        let mine = asked.all.filter { $0.table == "AddRepo" }.map(\.key)
        #expect(mine.count == 6 && mine.allSatisfy(keys.contains), "\(mine.filter { !keys.contains($0) })")
    }
}
