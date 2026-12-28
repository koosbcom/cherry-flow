import Foundation
import Testing
@testable import CherryCore

// CF-639: the project's Operator rule, off by default and dated when turned on.

@Suite struct OperatorRulesTests {
    @Test("Operator off by default: a rules entry without the key is off and has no date") func offByDefault() throws {
        #expect(!ProjectRules().operator && ProjectRules().operatorSince == nil)
        let rules = try JSONDecoder().decode(ProjectRules.self, from: Data(#"{"release":true,"text":"- a"}"#.utf8))
        #expect(!rules.operator && rules.operatorSince == nil)
        // A date left behind with the rule off is dropped, like feature auto-merge.
        let stale = try JSONDecoder().decode(ProjectRules.self, from: Data(#"{"operator":false,"operatorSince":5}"#.utf8))
        #expect(stale.operatorSince == nil)
    }

    @Test("Operator stamping: on stamps operatorSince and keeps the first date, off clears it") func stamping() {
        var rules = ProjectRules()
        rules.setOperator(true, now: ago(60))
        #expect(rules.operator && rules.operatorSince == ago(60))
        rules.setOperator(true, now: noon)
        #expect(rules.operatorSince == ago(60))
        rules.setOperator(false, now: noon)
        #expect(!rules.operator && rules.operatorSince == nil)
        // The rule alone is worth keeping in the book.
        var on = ProjectRules(); on.setOperator(true, now: noon)
        #expect(!on.isEmpty)
        var book = ProjectRulesBook(); book["p"] = on
        #expect(book["p"]?.operator == true)
    }

    @Test("Operator always writes the key, so the kit reads rules[project].operator") func alwaysWritten() throws {
        let off = try JSONSerialization.jsonObject(with: JSONEncoder().encode(ProjectRules(release: true))) as? [String: Any]
        #expect(off?["operator"] as? Bool == false)
        #expect(off?["operatorSince"] == nil)
        var rules = ProjectRules(); rules.setOperator(true, now: noon)
        let on = try JSONSerialization.jsonObject(with: JSONEncoder().encode(rules)) as? [String: Any]
        #expect(on?["operator"] as? Bool == true)
        #expect(on?["operatorSince"] != nil)
    }

    @Test("Operator old file round trip keeps every other rule") func oldFileRoundTrip() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cf639-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("project-rules.json")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("""
            {"Storefront":{"release":true,"releaseSince":1,"autoMerge":true,"autoMergeSince":2,
            "autoMergeFeature":true,"autoMergeFeatureSince":5,
            "refactor":true,"refactorSince":3,"lint":true,"lintSince":4,"text":"Keep PRs small"},
            "Docs":{"lint":true,"lintSince":6}}
            """.utf8).write(to: url)
        let expected = ProjectRules(release: true, releaseSince: Date(timeIntervalSinceReferenceDate: 1),
                                    autoMerge: true, autoMergeSince: Date(timeIntervalSinceReferenceDate: 2),
                                    autoMergeFeature: true, autoMergeFeatureSince: Date(timeIntervalSinceReferenceDate: 5),
                                    refactor: true, refactorSince: Date(timeIntervalSinceReferenceDate: 3),
                                    lint: true, lintSince: Date(timeIntervalSinceReferenceDate: 4), text: "Keep PRs small")
        let book = ProjectRulesBook.load(url: url)
        #expect(book["Storefront"] == expected)
        #expect(book["Docs"] == ProjectRules(lint: true, lintSince: Date(timeIntervalSinceReferenceDate: 6)))

        try book.save(url: url)
        let again = ProjectRulesBook.load(url: url)
        #expect(again == book)
        let raw = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: [String: Any]]
        #expect(raw?["Storefront"]?["operator"] as? Bool == false)
        #expect(raw?["Docs"]?["operator"] as? Bool == false)

        // Turning it on later keeps the rest.
        var on = again
        on["Storefront"]?.setOperator(true, now: noon)
        try on.save(url: url)
        let last = ProjectRulesBook.load(url: url)
        var want = expected; want.operator = true; want.operatorSince = noon
        #expect(last["Storefront"] == want)
        #expect(last["Docs"] == book["Docs"])
    }
}
