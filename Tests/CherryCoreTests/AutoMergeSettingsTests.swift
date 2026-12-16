import Foundation
import Testing
@testable import CherryCore

@Suite struct AutoMergeSettingsTests {
    // 2026-12-15 22:00:00 UTC.
    private static let resumed = Date(timeIntervalSince1970: 1_797_372_000)

    private func overridesText(_ s: AppSettings, locks: AutoMergeLocks = [:]) throws -> String {
        let o = dispatcherOverrides(settings: s, projects: [:], vaultFolders: [:], locks: locks) { _ in nil }
        let e = JSONEncoder(); e.outputFormatting = [.sortedKeys]
        return String(decoding: try e.encode(o), as: UTF8.self)
    }

    @Test("overrides carry the risk keys") func overridesCarryRiskKeys() throws {
        var s = AppSettings()
        var r = RepoSettings()
        r.riskComment = false; r.autoMerge = true; r.mergeReaches = .dev; r.riskLanguage = .ptBR; r.autoMergeResumedAt = Self.resumed
        s.repos["ACME/deals"] = r
        let o = dispatcherOverrides(settings: s, projects: [:], vaultFolders: [:]) { _ in nil }
        let ro = try #require(o.repos["ACME/deals"])
        #expect(ro.riskComment == false && ro.autoMerge == true && ro.mergeReaches == .dev && ro.riskLanguage == .ptBR)
        #expect(ro.autoMergeResumedAt == Self.resumed)
        let text = try overridesText(s)
        for pair in [#""riskComment":false"#, #""autoMerge":true"#, #""mergeReaches":"dev""#, #""riskLanguage":"pt-BR""#,
                     #""autoMergeResumedAt":"2026-12-15T22:00:00Z""#] {
            #expect(text.contains(pair), "missing \(pair) in \(text)")
        }
        // The overrides read back as they were written.
        let back = try JSONDecoder().decode(DispatcherOverrides.self, from: Data(text.utf8))
        #expect(back.repos["ACME/deals"] == ro)
        // Nil stays out of the JSON.
        var plain = AppSettings(); var p = RepoSettings(); p.requireCi = true; plain.repos["ACME/web"] = p
        let plainText = try overridesText(plain)
        for key in ["riskComment", "autoMerge", "mergeReaches", "riskLanguage", "autoMergeResumedAt"] {
            #expect(!plainText.contains("\"\(key)\""), "\(key) written while nil: \(plainText)")
        }
        #expect(plainText.contains(#""requireCi":true"#))
        // A repo with only a risk key still gets an entry.
        var only = AppSettings(); var q = RepoSettings(); q.riskComment = false; only.repos["ACME/api"] = q
        #expect(dispatcherOverrides(settings: only, projects: [:], vaultFolders: [:]) { _ in nil }.repos["ACME/api"]?.riskComment == false)
    }

    @Test("old settings decode") func oldSettingsDecode() throws {
        let old = json(#"{"repos":{"ACME/deals":{"requireCi":false,"converge":true,"models":{}}},"reviewerFixes":true}"#)
        let s = try JSONDecoder().decode(AppSettings.self, from: old)
        let r = try #require(s.repos["ACME/deals"])
        #expect(r.requireCi == false && r.converge == true)
        #expect(r.riskComment == nil && r.autoMerge == nil && r.mergeReaches == nil && r.riskLanguage == nil && r.autoMergeResumedAt == nil)
        // New settings round-trip through the app's plain encoder.
        var n = RepoSettings(); n.requireCi = true; n.autoMerge = true; n.mergeReaches = .prod; n.riskLanguage = .en; n.autoMergeResumedAt = Self.resumed
        var all = AppSettings(); all.repos["ACME/web"] = n
        let data = try JSONEncoder().encode(all)
        #expect(String(decoding: data, as: UTF8.self).contains(#""autoMergeResumedAt":"2026-12-15T22:00:00Z""#))
        #expect(try JSONDecoder().decode(AppSettings.self, from: data).repos["ACME/web"] == n)
        // An old override entry decodes too.
        let ro = try JSONDecoder().decode(RepoOverride.self, from: json(#"{"requireCi":true}"#))
        #expect(ro.requireCi == true && ro.autoMerge == nil && ro.autoMergeResumedAt == nil)
    }

    @Test("lock comes from the locks file") func lockFromFile() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cf-locks-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(readAutoMergeLocks(dir: dir) == nil) // no file yet
        try json(#"{"acme/api":"owner keeps merges by hand"}"#).write(to: dir.appendingPathComponent("auto-merge-locks.json"))
        let locks = try #require(readAutoMergeLocks(dir: dir))
        #expect(autoMergeLock(repo: "ACME/api", locks: locks) == "owner keeps merges by hand")
        #expect(autoMergeLock(repo: "acme/API", locks: locks) == "owner keeps merges by hand")
        #expect(autoMergeLock(repo: "ACME/web", locks: locks) == nil)
        #expect(autoMergeLock(repo: "ACME/api", locks: [:]) == nil)
    }

    @Test("locked repo never writes autoMerge") func lockedRepoNeverWritesAutoMerge() throws {
        let locks: AutoMergeLocks = ["acme/api": "owner keeps merges by hand"]
        var s = AppSettings()
        var api = RepoSettings(); api.autoMerge = true; api.riskComment = false
        var web = RepoSettings(); web.autoMerge = true
        s.repos["ACME/api"] = api; s.repos["ACME/web"] = web
        let o = dispatcherOverrides(settings: s, projects: [:], vaultFolders: [:], locks: locks) { _ in nil }
        #expect(o.repos["ACME/api"]?.autoMerge == nil)
        #expect(o.repos["ACME/api"]?.riskComment == false) // other keys still go
        #expect(o.repos["ACME/web"]?.autoMerge == true)
        let text = try overridesText(s, locks: locks)
        #expect(!text.contains(#""ACME/api":{"autoMerge""#))
        // A locked repo with nothing but autoMerge gets no entry at all.
        var only = AppSettings(); only.repos["ACME/api"] = { var r = RepoSettings(); r.autoMerge = true; return r }()
        #expect(dispatcherOverrides(settings: only, projects: [:], vaultFolders: [:], locks: locks) { _ in nil }.repos["ACME/api"] == nil)
    }

    @Test("config default reads mergeOnGreen") func configDefault() {
        let config = json(#"{"repos":{"ACME/deals":{"mergeOnGreen":true},"ACME/api":{"autoMerge":true},"ACME/web":{"requireCi":true}}}"#)
        #expect(configAutoMerge(configJSON: config, repo: "ACME/deals"))
        #expect(configAutoMerge(configJSON: config, repo: "acme/deals"))
        #expect(configAutoMerge(configJSON: config, repo: "ACME/api"))
        #expect(!configAutoMerge(configJSON: config, repo: "ACME/web"))
        #expect(!configAutoMerge(configJSON: config, repo: "ACME/missing"))
        #expect(!configAutoMerge(configJSON: json("not json"), repo: "ACME/deals"))
    }

    @Test("pause until resumed") func pauseUntilResumed() {
        let pause = RiskPause(at: noon, pr: 7, revertPr: 8)
        let state = RiskState(pauses: ["ACME/deals": pause])
        #expect(autoMergePause(repo: "ACME/deals", state: state, resumedAt: nil) == pause)
        #expect(autoMergePause(repo: "acme/deals", state: state, resumedAt: nil) == pause)
        #expect(autoMergePause(repo: "ACME/deals", state: state, resumedAt: noon.addingTimeInterval(60)) == nil)
        #expect(autoMergePause(repo: "ACME/deals", state: state, resumedAt: noon.addingTimeInterval(-60)) == pause)
        #expect(autoMergePause(repo: "ACME/web", state: state, resumedAt: nil) == nil)
    }

    @Test("risk comment is on by default") func riskCommentDefault() {
        #expect(riskCommentOn(nil, override: nil))
        #expect(riskCommentOn(RepoSettings(), override: RepoOverride()))
        var off = RepoSettings(); off.riskComment = false
        #expect(!riskCommentOn(off, override: nil))
        var oOff = RepoOverride(); oOff.riskComment = false
        #expect(!riskCommentOn(nil, override: oOff))
    }
}
