import Foundation

/// `dispatcherOverrides` with the owner's locks read from auto-merge-locks.json in `dispatcherDir`, so the app never
/// writes `autoMerge` for a locked repo. No folder or no file: nothing is locked.
public func dispatcherOverridesReadingLocks(settings: AppSettings, projects: [String: ProjectStep9], vaultFolders: [String: String],
                                            configBusinesses: Set<String> = [], configRepos: Set<String> = [], configTaken: Set<String> = [],
                                            dispatcherDir: URL?,
                                            businessOf: (String) -> String?) -> DispatcherOverrides {
    let locks = dispatcherDir.flatMap { readAutoMergeLocks(dir: $0) } ?? [:]
    return dispatcherOverrides(settings: settings, projects: projects, vaultFolders: vaultFolders, configBusinesses: configBusinesses,
                               configRepos: configRepos, configTaken: configTaken, locks: locks, businessOf: businessOf)
}
