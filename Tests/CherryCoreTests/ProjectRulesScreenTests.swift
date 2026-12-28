import Foundation
import Testing
@testable import CherryCore

/// A fresh folder per test; the rules file sits inside it and is not written yet.
private func rulesFile() -> URL {
    FileManager.default.temporaryDirectory
        .appendingPathComponent("rules-screen-\(UUID().uuidString)")
        .appendingPathComponent("project-rules.json")
}

private func cleanUp(_ url: URL) {
    try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
}

private func opened(_ project: String, _ url: URL) -> ProjectRulesScreen {
    var screen = ProjectRulesScreen(project: project, url: url)
    screen.load()
    return screen
}

@Suite struct ProjectRulesScreenTests {
    @Test("a project without rules opens with release off and no text") func opensEmpty() {
        let url = rulesFile(); defer { cleanUp(url) }
        let screen = opened("Storefront", url)
        #expect(screen.release == false)
        #expect(screen.text == "")
        #expect(screen.count == "0 / 2000")
        #expect(screen.problem == nil)
    }

    @Test("D3 a project without rules opens with all four rules off; auto-merge alone enables Save and stamps its date") func fourRulesOff() throws {
        let url = rulesFile(); defer { cleanUp(url) }
        var screen = opened("Storefront", url)
        #expect(screen.release == false)
        #expect(screen.autoMerge == false)
        #expect(screen.refactor == false)
        #expect(screen.lint == false)
        #expect(screen.canSave == false)
        screen.autoMerge = true
        #expect(screen.canSave)
        screen.save(now: noon)
        #expect(screen.problem == nil)
        #expect(screen.canSave == false)
        let saved = ProjectRulesBook.load(url: url)["Storefront"]
        #expect(saved?.autoMerge == true)
        #expect(saved?.autoMergeSince == noon)
        #expect(saved?.release == false && saved?.refactor == false && saved?.lint == false)
        let again = opened("Storefront", url)
        #expect(again.autoMerge == true && again.refactor == false && again.lint == false)
    }

    @Test("AC1 a legacy rules file keeps every existing rule and starts with feature auto-merge off")
    func legacyFeatureAutoMerge() throws {
        let url = rulesFile(); defer { cleanUp(url) }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("""
            {"Storefront":{"release":true,"releaseSince":1,"autoMerge":true,"autoMergeSince":2,
            "refactor":true,"refactorSince":3,"lint":true,"lintSince":4,"text":"Keep PRs small"}}
            """.utf8).write(to: url)
        let rules = try #require(ProjectRulesBook.load(url: url)["Storefront"])
        #expect(rules == ProjectRules(release: true, releaseSince: Date(timeIntervalSinceReferenceDate: 1),
                                      autoMerge: true, autoMergeSince: Date(timeIntervalSinceReferenceDate: 2),
                                      refactor: true, refactorSince: Date(timeIntervalSinceReferenceDate: 3),
                                      lint: true, lintSince: Date(timeIntervalSinceReferenceDate: 4), text: "Keep PRs small"))
        #expect(!rules.autoMergeFeature && rules.autoMergeFeatureSince == nil)
    }

    @Test("AC2 feature auto-merge alone can save, keeps its first date, and clears the date when turned off")
    func featureAutoMergeStamp() throws {
        let url = rulesFile(); defer { cleanUp(url) }
        var screen = opened("Storefront", url)
        #expect(!screen.autoMergeFeature && !screen.canSave)
        screen.autoMergeFeature = true
        #expect(screen.canSave)
        screen.save(now: ago(30))

        var again = opened("Storefront", url)
        #expect(again.autoMergeFeature && !again.autoMerge)
        again.text = "Keep PRs small"
        again.save(now: noon)
        let on = try #require(ProjectRulesBook.load(url: url)["Storefront"])
        #expect(on.autoMergeFeature && on.autoMergeFeatureSince == ago(30))

        again.autoMergeFeature = false
        again.save(now: noon)
        let off = try #require(ProjectRulesBook.load(url: url)["Storefront"])
        #expect(!off.autoMergeFeature && off.autoMergeFeatureSince == nil)
    }

    @Test("ProjectRulesScreen shows Operator off by default") func operatorOffByDefault() {
        let url = rulesFile(); defer { cleanUp(url) }
        let screen = opened("Storefront", url)
        #expect(screen.operator == false)
        #expect(screen.canSave == false)
        #expect(FileManager.default.fileExists(atPath: url.path) == false)
    }

    @Test("toggle writes operator and operatorSince") func operatorToggle() throws {
        let url = rulesFile(); defer { cleanUp(url) }
        var screen = opened("Storefront", url)
        screen.operator = true
        #expect(screen.canSave)
        screen.save(now: ago(30))
        #expect(screen.problem == nil && !screen.canSave)
        let on = try #require(ProjectRulesBook.load(url: url)["Storefront"])
        #expect(on.operator && on.operatorSince == ago(30))
        #expect(!on.release && !on.autoMerge && !on.autoMergeFeature && !on.refactor && !on.lint)
        let raw = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: [String: Any]]
        #expect(raw?["Storefront"]?["operator"] as? Bool == true)
        #expect(raw?["Storefront"]?["operatorSince"] != nil)

        // Staying on keeps the first date.
        var again = opened("Storefront", url)
        #expect(again.operator)
        again.text = "Keep PRs small"
        again.save(now: noon)
        #expect(ProjectRulesBook.load(url: url)["Storefront"]?.operatorSince == ago(30))

        again.operator = false
        #expect(again.canSave)
        again.save(now: noon)
        let off = try #require(ProjectRulesBook.load(url: url)["Storefront"])
        #expect(!off.operator && off.operatorSince == nil)
        let rawOff = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: [String: Any]]
        #expect(rawOff?["Storefront"]?["operator"] as? Bool == false)
        #expect(rawOff?["Storefront"]?["operatorSince"] == nil)
    }

    @Test("F1 turning Operator off when it is the only rule writes operator false, not a dropped project")
    func operatorOffAsOnlyRule() throws {
        let url = rulesFile(); defer { cleanUp(url) }
        var screen = opened("Storefront", url)
        screen.operator = true
        screen.save(now: ago(30))

        var again = opened("Storefront", url)
        #expect(again.operator && again.text.isEmpty)
        again.operator = false
        #expect(again.canSave)
        again.save(now: noon)
        #expect(again.problem == nil && !again.operator && !again.canSave)
        let off = try #require(ProjectRulesBook.load(url: url)["Storefront"])
        #expect(!off.operator && off.operatorSince == nil)
        let raw = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: [String: Any]]
        #expect(raw?["Storefront"]?["operator"] as? Bool == false)
        #expect(raw?["Storefront"]?.keys.contains("operatorSince") == false)

        // Saving off again changes nothing; turning it on again stamps the new time.
        let reopened = opened("Storefront", url)
        #expect(!reopened.operator && !reopened.canSave)
        var on = reopened
        on.operator = true
        on.save(now: noon)
        #expect(ProjectRulesBook.load(url: url)["Storefront"]?.operatorSince == noon)
    }

    @Test("F1 a project that never had Operator on is still not written when nothing is on")
    func untouchedProjectStaysOut() throws {
        let url = rulesFile(); defer { cleanUp(url) }
        try ProjectRulesBook(rules: ["Storefront": ProjectRules(text: "Keep PRs small")]).save(url: url)
        var screen = opened("Storefront", url)
        screen.text = ""
        screen.save(now: noon)
        #expect(ProjectRulesBook.load(url: url)["Storefront"] == nil)
    }

    @Test("D3 refactor and lint each enable Save and are written with their dates; turning one off clears it") func refactorAndLint() throws {
        let url = rulesFile(); defer { cleanUp(url) }
        var screen = opened("Storefront", url)
        screen.refactor = true
        #expect(screen.canSave)
        screen.lint = true
        screen.save(now: ago(30))
        var saved = ProjectRulesBook.load(url: url)["Storefront"]
        #expect(saved?.refactorSince == ago(30))
        #expect(saved?.lintSince == ago(30))

        var again = opened("Storefront", url)
        #expect(again.refactor && again.lint)
        again.lint = false
        #expect(again.canSave)
        again.save(now: noon)
        saved = ProjectRulesBook.load(url: url)["Storefront"]
        #expect(saved?.refactorSince == ago(30))
        #expect(saved?.lint == false && saved?.lintSince == nil)
    }

    @Test("S2 turning release on and saving stamps releaseSince and survives a reload") func releaseOn() throws {
        let url = rulesFile(); defer { cleanUp(url) }
        var screen = opened("Storefront", url)
        screen.release = true
        screen.text = "Keep PRs small"
        #expect(screen.canSave)
        screen.save(now: ago(30))
        #expect(screen.problem == nil)
        #expect(screen.canSave == false)

        let book = ProjectRulesBook.load(url: url)
        #expect(book["Storefront"] == ProjectRules(release: true, releaseSince: ago(30), text: "Keep PRs small"))
        let again = opened("Storefront", url)
        #expect(again.release == true)
        #expect(again.text == "Keep PRs small")
    }

    @Test("saving again with release still on keeps the first releaseSince") func releaseStaysOn() {
        let url = rulesFile(); defer { cleanUp(url) }
        var screen = opened("Storefront", url)
        screen.release = true
        screen.save(now: ago(60))

        var again = opened("Storefront", url)
        again.text = "Keep PRs small"
        again.save(now: noon)
        #expect(ProjectRulesBook.load(url: url)["Storefront"]?.releaseSince == ago(60))
    }

    @Test("turning release off clears releaseSince") func releaseOff() {
        let url = rulesFile(); defer { cleanUp(url) }
        var screen = opened("Storefront", url)
        screen.release = true
        screen.text = "Keep PRs small"
        screen.save(now: ago(120))

        screen.release = false
        screen.save(now: ago(60))
        #expect(ProjectRulesBook.load(url: url)["Storefront"] == ProjectRules(release: false, releaseSince: nil, text: "Keep PRs small"))

        // Decided 2026-12-17: turning it on again, even the same day, stamps the new time, never the older one.
        var again = opened("Storefront", url)
        again.release = true
        again.save(now: noon)
        #expect(ProjectRulesBook.load(url: url)["Storefront"]?.releaseSince == noon)
    }

    @Test("a GitHub token or more than 2000 characters keeps Save off; a skip-tests line only warns") func blocking() {
        let url = rulesFile(); defer { cleanUp(url) }
        var screen = opened("Storefront", url)

        screen.text = "Use ghp_" + String(repeating: "a", count: 30) + " to push"
        #expect(screen.blocking == ["a GitHub token"])
        #expect(screen.canSave == false)

        screen.text = String(repeating: "x", count: 2001)
        #expect(screen.count == "2001 / 2000")
        #expect(screen.blocking == ["longer than 2000 characters"])
        #expect(screen.canSave == false)
        screen.save(now: noon)
        #expect(FileManager.default.fileExists(atPath: url.path) == false)

        screen.text = "Skip the tests when in a hurry"
        #expect(screen.blocking == [])
        #expect(screen.warnings.isEmpty == false)
        #expect(screen.canSave)
    }

    @Test("nothing changed keeps Save off") func unchanged() {
        let url = rulesFile(); defer { cleanUp(url) }
        var screen = opened("Storefront", url)
        #expect(screen.canSave == false)
        screen.text = "Keep PRs small"
        #expect(screen.canSave)
        screen.text = ""
        #expect(screen.canSave == false)

        screen.text = "Keep PRs small"
        screen.save(now: noon)
        let again = opened("Storefront", url)
        #expect(again.canSave == false)
    }

    @Test("saving keeps other projects' rules in the file") func otherProjects() throws {
        let url = rulesFile(); defer { cleanUp(url) }
        try ProjectRulesBook(rules: ["Garden": ProjectRules(text: "Ask before deploying")]).save(url: url)
        var screen = opened("Storefront", url)
        screen.text = "Keep PRs small"
        screen.save(now: noon)
        let book = ProjectRulesBook.load(url: url)
        #expect(book["Garden"]?.text == "Ask before deploying")
        #expect(book["Storefront"]?.text == "Keep PRs small")
    }

    @Test("renaming the project moves its rules in the file; deleting removes them") func renameAndDelete() throws {
        let url = rulesFile(); defer { cleanUp(url) }
        let rules = ProjectRules(release: true, releaseSince: ago(90), text: "Keep PRs small")
        try ProjectRulesBook(rules: ["Storefront": rules, "Garden": ProjectRules(text: "Ask before deploying")]).save(url: url)

        try moveProjectRules(url: url, from: "Storefront", to: "Shopfront")
        var book = ProjectRulesBook.load(url: url)
        #expect(book["Storefront"] == nil)
        #expect(book["Shopfront"] == rules)
        #expect(book["Garden"]?.text == "Ask before deploying")

        try dropProjectRules(url: url, project: "Shopfront")
        book = ProjectRulesBook.load(url: url)
        #expect(book["Shopfront"] == nil)
        #expect(book["Garden"]?.text == "Ask before deploying")

        // No file: nothing to do and nothing written.
        let missing = rulesFile(); defer { cleanUp(missing) }
        try moveProjectRules(url: missing, from: "Storefront", to: "Shopfront")
        try dropProjectRules(url: missing, project: "Storefront")
        #expect(FileManager.default.fileExists(atPath: missing.path) == false)
    }

    @Test("an unwritable file sets problem and keeps the old rules") func unwritable() throws {
        let url = rulesFile(); defer { cleanUp(url) }
        let old = ProjectRules(text: "Keep PRs small")
        try ProjectRulesBook(rules: ["Storefront": old]).save(url: url)
        let folder = url.deletingLastPathComponent()
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path) }

        var screen = opened("Storefront", url)
        screen.text = "Squash every merge"
        screen.release = true
        screen.save(now: noon)
        #expect(screen.problem != nil)
        #expect(screen.canSave, "the edit is still unsaved")
        #expect(ProjectRulesBook.load(url: url)["Storefront"] == old)
    }

    @Test("an unreadable file is kept as it is and every operation reports it") func unreadable() throws {
        let url = rulesFile(); defer { cleanUp(url) }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let broken = Data("{\"Garden\": {\"text\": \"Ask before".utf8)
        try broken.write(to: url)

        var screen = ProjectRulesScreen(project: "Storefront", url: url)
        screen.load()
        #expect(screen.problem != nil)
        screen.text = "Keep PRs small"
        screen.save(now: noon)
        #expect(screen.problem != nil)
        #expect(try Data(contentsOf: url) == broken)

        #expect(throws: (any Error).self) { try moveProjectRules(url: url, from: "Garden", to: "Shed") }
        #expect(throws: (any Error).self) { try dropProjectRules(url: url, project: "Garden") }
        #expect(try Data(contentsOf: url) == broken)
    }

    @Test("clearing the text to blanks deletes the rules and leaves nothing to save") func blankText() throws {
        let url = rulesFile(); defer { cleanUp(url) }
        try ProjectRulesBook(rules: ["Storefront": ProjectRules(text: "Keep PRs small")]).save(url: url)
        var screen = opened("Storefront", url)
        screen.text = "  \n \n"
        #expect(screen.canSave)
        screen.save(now: noon)
        #expect(screen.problem == nil)
        #expect(ProjectRulesBook.load(url: url)["Storefront"] == nil)
        #expect(screen.text == "")
        #expect(screen.canSave == false)
    }

    @Test("saves of different projects at the same time all stay in the file") func concurrentSaves() {
        let url = rulesFile(); defer { cleanUp(url) }
        DispatchQueue.concurrentPerform(iterations: 32) { i in
            var screen = opened("Project \(i)", url)
            screen.text = "Rule \(i)"
            screen.save(now: noon)
        }
        let book = ProjectRulesBook.load(url: url)
        #expect(book.rules.count == 32)
        #expect((0..<32).allSatisfy { book["Project \($0)"]?.text == "Rule \($0)" })
    }

    @Test("a file the folder's permissions hide is reported, not taken as missing") func untraversable() throws {
        let url = rulesFile(); defer { cleanUp(url) }
        try ProjectRulesBook(rules: ["Garden": ProjectRules(text: "Ask before deploying")]).save(url: url)
        let folder = url.deletingLastPathComponent()
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path) }

        var screen = ProjectRulesScreen(project: "Garden", url: url)
        screen.load()
        #expect(screen.problem != nil)
        #expect(throws: (any Error).self) { try moveProjectRules(url: url, from: "Garden", to: "Shed") }
        #expect(throws: (any Error).self) { try dropProjectRules(url: url, project: "Garden") }
    }

    @Test("the reason in a problem is translated too") func translatedReason() throws {
        let url = rulesFile(); defer { cleanUp(url) }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: url)
        let problem = withCoreText({ key, table in "[\(table)] \(key)" }) {
            var screen = ProjectRulesScreen(project: "Garden", url: url)
            screen.load()
            return screen.problem
        }
        #expect(problem?.contains("[ProjectRules] project-rules.json could not be read") == true)
    }

    @Test("a rules file that is a symlink to nothing is reported and left in place") func danglingSymlink() throws {
        let url = rulesFile(); defer { cleanUp(url) }
        let folder = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let target = folder.appendingPathComponent("gone/project-rules.json").path
        try FileManager.default.createSymbolicLink(atPath: url.path, withDestinationPath: target)

        var screen = opened("Storefront", url)
        screen.text = "Keep PRs small"
        screen.save(now: noon)
        #expect(screen.problem != nil)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: url.path) == target)

        #expect(throws: (any Error).self) { try moveProjectRules(url: url, from: "Storefront", to: "Shopfront") }
        #expect(throws: (any Error).self) { try dropProjectRules(url: url, project: "Storefront") }
    }
}
