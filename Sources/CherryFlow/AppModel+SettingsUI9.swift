import Foundation
import CherryCore

struct ToolCheckResult: Sendable {
    let text: String
    let healthy: Bool
}

// Step 9, part 5: small read-only helpers the Settings window needs. No storage of its own: every change goes through
// `setAppSettings` and `setStep9`.
extension AppModel {
    /// The repos Settings ▸ Dispatcher lists: those config.json serves (the board's repos on the sample board), plus any
    /// with saved settings, so a repo that left config.json can still be cleared.
    var settingsRepos: [String] {
        let served = sample ? Set(snapshot.tasks.compactMap(\.repo)) : Set(taskRepos)
        return served.union(appSettings.repos.keys).sorted()
    }

    func settingsModelProblems(_ settings: AppSettings, projects: [String: ProjectStep9]) -> [String] {
        // CLI catalogs provide suggestions. An unlisted ID can still be entered by hand.
        modelSettingsProblems(settings, projects: projects, known: nil, businessOf: projectBusiness(),
                              configPicks: configPicks(), connectedProviders: settings.connectedProviders)
    }

    /// The vault status line of one project, when its vault exists.
    func projectVaultStatus(_ project: String) -> VaultProjectStatus? { vaultStatus.first { $0.project == project } }

    /// True when the dispatcher's config.json has a `graphify` key (`apply.sh graphify-on` ran); until then the per-project
    /// graphify switch has no effect on the dispatcher.
    var graphifyConfigured: Bool {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: folder).appendingPathComponent("config.json")),
              let c = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return false }
        return c["graphify"] != nil
    }
}
