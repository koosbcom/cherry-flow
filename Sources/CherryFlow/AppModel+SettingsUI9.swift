import Foundation
import CherryCore

// Step 9, part 5: small read-only helpers the Settings window needs. No storage of its own: every change goes through
// `setAppSettings` and `setStep9`.
extension AppModel {
    /// The repos Settings ▸ Dispatcher lists: those config.json serves (the board's repos on the sample board), plus any
    /// with saved settings, so a repo that left config.json can still be cleared.
    var settingsRepos: [String] {
        let served = sample ? Set(snapshot.tasks.compactMap(\.repo)) : Set(taskRepos)
        return served.union(appSettings.repos.keys).sorted()
    }

    /// The vault status line of one project, when its vault exists.
    func vaultStatus(of project: String) -> VaultProjectStatus? { vaultStatus.first { $0.project == project } }

    /// True when a `toolCheck` value reads as a version rather than a problem: it has a digit and no word of trouble.
    func toolLooksFine(_ value: String) -> Bool {
        let v = value.lowercased()
        let trouble = ["not ", "missing", "fail", "error", "can't", "cannot", "needs", "older", "expected", "no "]
        return v.contains { $0.isNumber } && !trouble.contains { v.contains($0) }
    }
}
