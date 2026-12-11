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

    /// True when a `toolCheck` value is one of part 4's success lines (`toolReport`): a bare "x.y.z" version, or "works"
    /// when the tool ran but printed no version (t3ctl). Anything else is a problem sentence.
    func toolLooksFine(_ value: String) -> Bool {
        if value == "works" { return true }
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 3 && parts.allSatisfy { !$0.isEmpty && $0.allSatisfy { $0.isASCII && $0.isNumber } }
    }

    /// True when the dispatcher's config.json has a `graphify` key (`apply.sh graphify-on` ran); until then the per-project
    /// graphify switch has no effect on the dispatcher.
    var graphifyConfigured: Bool {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: folder).appendingPathComponent("config.json")),
              let c = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return false }
        return c["graphify"] != nil
    }
}
