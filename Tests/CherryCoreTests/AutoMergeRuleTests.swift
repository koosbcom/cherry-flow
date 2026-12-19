import Foundation
import Testing
@testable import CherryCore

// CF-466: the project's auto-merge rule turns on every repo's Settings row, and a repo turned off by hand stays off.

@Suite struct AutoMergeRuleTests {
    static let repos = ["acme/api", "acme/web", "acme/jobs"]

    private func overrides(_ s: AppSettings, dir: URL? = nil) -> DispatcherOverrides {
        dispatcherOverridesReadingLocks(settings: s, projects: [:], vaultFolders: [:], dispatcherDir: dir) { _ in nil }
    }

    @Test("S1 rule on turns on every repo, and an old settings.json loads the same") func ruleOnTurnsOnEveryRepo() throws {
        var start = AppSettings()
        var off = RepoSettings(); off.autoMerge = false; off.requireCi = true
        start.repos["acme/web"] = off
        let s = autoMergeRuleSettings(repos: Self.repos, settings: start, old: false, new: true)
        for repo in Self.repos {
            #expect(s.repos[repo]?.autoMerge == true, "\(repo)")
            #expect(s.repos[repo]?.autoMergeByRule == true, "\(repo)")
        }
        // Other keys of a repo are kept.
        #expect(s.repos["acme/web"]?.requireCi == true)
        // A file written before the rule has no autoMergeByRule: it reads as off and the rest is the same.
        let old = #"{"repos":{"acme/api":{"autoMerge":true,"models":{}}}}"#
        let loaded = try JSONDecoder().decode(AppSettings.self, from: Data(old.utf8))
        var expected = AppSettings(); var r = RepoSettings(); r.autoMerge = true; expected.repos["acme/api"] = r
        #expect(loaded == expected)
        #expect(loaded.repos["acme/api"]?.autoMergeByRule ?? false == false)
        // And the flag survives a save.
        let back = try JSONDecoder().decode(AppSettings.self, from: try JSONEncoder().encode(s))
        #expect(back.repos["acme/api"]?.autoMergeByRule == true)
    }

    @Test("S1 a repo turned off after the rule stays off while the rule is kept") func manualOffStaysOff() {
        var s = autoMergeRuleSettings(repos: Self.repos, settings: AppSettings(), old: false, new: true)
        s.repos["acme/web"]?.autoMerge = false
        let kept = autoMergeRuleSettings(repos: Self.repos, settings: s, old: true, new: true)
        #expect(kept == s)
        #expect(kept.repos["acme/web"]?.autoMerge == false)
        let o = overrides(kept)
        #expect(o.repos["acme/web"]?.autoMerge == false)
        #expect(o.repos["acme/api"]?.autoMerge == true)
        #expect(o.repos["acme/jobs"]?.autoMerge == true)
        // Off with the rule kept off changes nothing either.
        #expect(autoMergeRuleSettings(repos: Self.repos, settings: s, old: false, new: false) == s)
    }

    @Test("S1 a locked repo is on in Settings, and the overrides never write autoMerge for it") func lockedRepo() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cf466-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data(#"{"acme/api":"Owner keeps this repo manual."}"#.utf8).write(to: dir.appendingPathComponent("auto-merge-locks.json"))
        let s = autoMergeRuleSettings(repos: Self.repos, settings: AppSettings(), old: false, new: true)
        #expect(s.repos["acme/api"]?.autoMerge == true)
        let o = overrides(s, dir: dir)
        #expect(o.repos["acme/api"]?.autoMerge == nil)
        #expect(o.repos["acme/web"]?.autoMerge == true)
    }

    @Test("S1 rule off undoes only what the rule turned on") func ruleOffUndoesOnlyTheRule() {
        var start = AppSettings()
        var before = RepoSettings(); before.autoMerge = true
        start.repos["acme/jobs"] = before
        var s = autoMergeRuleSettings(repos: Self.repos, settings: start, old: false, new: true)
        #expect(s.repos["acme/jobs"]?.autoMergeByRule ?? false == false)
        // A repo outside the project is never touched.
        var other = RepoSettings(); other.autoMerge = false
        s.repos["acme/other"] = other
        let off = autoMergeRuleSettings(repos: ["acme/api", "acme/jobs"], settings: s, old: true, new: false)
        #expect(off.repos["acme/api"]?.autoMerge == nil)
        #expect(off.repos["acme/jobs"]?.autoMerge == true)
        #expect(off.repos["acme/other"] == other)
        for repo in ["acme/api", "acme/jobs"] { #expect(off.repos[repo]?.autoMergeByRule ?? false == false, "\(repo)") }
    }

    @Test("S1 rule off keeps a repo the rule turned on and the owner later turned off") func ruleOffKeepsManualOff() {
        var s = autoMergeRuleSettings(repos: Self.repos, settings: AppSettings(), old: false, new: true)
        s.repos["acme/web"]?.autoMerge = false
        let off = autoMergeRuleSettings(repos: Self.repos, settings: s, old: true, new: false)
        #expect(off.repos["acme/web"]?.autoMerge == false)
        #expect(off.repos["acme/api"]?.autoMerge == nil)
        #expect(off.repos["acme/jobs"]?.autoMerge == nil)
        for repo in Self.repos { #expect(off.repos[repo]?.autoMergeByRule ?? false == false, "\(repo)") }
    }

    @Test("S1 a repo matched in another spelling is the same repo") func caseInsensitiveRepo() {
        var start = AppSettings()
        var r = RepoSettings(); r.requireCi = true
        start.repos["ACME/Api"] = r
        let s = autoMergeRuleSettings(repos: ["acme/api"], settings: start, old: false, new: true)
        #expect(s.repos.count == 1)
        #expect(s.repos["ACME/Api"]?.autoMerge == true && s.repos["ACME/Api"]?.requireCi == true)
    }

    @Test("S1 a repo added to the project is on only while the rule is on") func addedRepo() {
        let on = addedRepoSettings(repo: "acme/new", settings: AppSettings(), ruleOn: true)
        #expect(on.repos["acme/new"]?.autoMerge == true)
        #expect(on.repos["acme/new"]?.autoMergeByRule == true)
        #expect(addedRepoSettings(repo: "acme/new", settings: AppSettings(), ruleOn: false) == AppSettings())
    }
}
