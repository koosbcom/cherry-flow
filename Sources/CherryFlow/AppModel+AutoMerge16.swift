import Foundation
import CherryCore

/// What the repo section shows for auto-merge, read from the dispatcher folder.
struct AutoMergeRepoState {
    /// config.json's default for the repo.
    var configDefault: Bool
    /// Nil when auto-merge-locks.json does not exist yet.
    var locksPublished: Bool
    /// Why the owner locked auto-merge here, or nil.
    var lock: String?
    /// The pause that still holds, or nil.
    var pause: RiskPause?
}

// Step 16: the risk rows of Settings ▸ repo section. The app only reads auto-merge-locks.json and risk-state.json;
// Resume writes `autoMergeResumedAt` to settings.json, which reaches the dispatcher through the overrides file.
extension AppModel {
    private var dispatcherDir: URL { URL(fileURLWithPath: folder) }

    /// risk-state.json in the dispatcher folder; missing or unreadable reads as no pauses.
    func readRiskState() -> RiskState {
        guard let data = try? Data(contentsOf: dispatcherDir.appendingPathComponent("risk-state.json")),
              let state = try? riskJSONDecoder().decode(RiskState.self, from: data) else { return RiskState() }
        return state
    }

    func autoMergeState(_ repo: String) -> AutoMergeRepoState {
        let config = (try? Data(contentsOf: dispatcherDir.appendingPathComponent("config.json"))) ?? Data()
        let locks = sample ? AutoMergeLocks() : readAutoMergeLocks(dir: dispatcherDir)
        let resumed = appSettings.repos[repo]?.autoMergeResumedAt
        return AutoMergeRepoState(configDefault: configAutoMerge(configJSON: config, repo: repo),
                                  locksPublished: locks != nil,
                                  lock: locks.flatMap { autoMergeLock(repo: repo, locks: $0) },
                                  pause: sample ? nil : autoMergePause(repo: repo, state: readRiskState(), resumedAt: resumed))
    }

    /// The pause line of the repo section.
    func autoMergePauseLine(_ p: RiskPause) -> String {
        let date = p.at.formatted(date: .abbreviated, time: .shortened)
        return String(localized: "Paused: #\(p.revertPr) reverted #\(p.pr) on \(date)", table: "AutoMerge", bundle: .cherry)
    }

    /// Lifts the pause: a pause that started before now no longer holds.
    @discardableResult func resumeAutoMerge(_ repo: String, now: Date = Date()) -> Bool {
        var n = appSettings
        var r = n.repos[repo] ?? RepoSettings()
        r.autoMergeResumedAt = now
        n.repos[repo] = r
        return setAppSettings(n).isEmpty
    }
}
