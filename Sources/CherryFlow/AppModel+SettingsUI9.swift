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
    func projectVaultStatus(_ project: String) -> VaultProjectStatus? { vaultStatus.first { $0.project == project } }

    /// True when a `toolCheck` value is a bare version ("0.9.129"); a problem is a sentence ("not found",
    /// "2.63.0, but not signed in: run gh auth login", "0.9.100, expected 0.9.129: …").
    func toolLooksFine(_ value: String) -> Bool {
        let v = value.trimmingCharacters(in: .whitespaces)
        guard let first = v.first, first.isNumber || (first == "v" && v.dropFirst().first?.isNumber == true) else { return false }
        return !v.contains { $0.isWhitespace || $0 == "," || $0 == ":" }
    }
}
