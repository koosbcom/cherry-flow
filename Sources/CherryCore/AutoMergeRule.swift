import Foundation

// CF-466: the project's auto-merge rule only turns on the auto-merge each repo already has (Settings ▸ repo ▸ Auto-merge);
// the risk gate and the owner's locks stay as they are, and a repo turned off by hand in Settings stays off.

/// Settings after the project's auto-merge rule goes from `old` to `new`, for the project's `repos`.
/// On: every repo whose auto-merge is unset or off is turned on and marked as turned on by the rule (a locked repo too:
/// the overrides still never write `autoMerge` for it). Off: a repo the rule turned on and that is still on goes back to
/// unset (config.json's default); one turned off by hand stays off, one that was on before the rule stays on, and no repo
/// keeps the rule's mark. No change: nothing changes, so an off set in Settings later stays off.
public func autoMergeRuleSettings(repos: [String], settings: AppSettings, old: Bool, new: Bool) -> AppSettings {
    guard old != new else { return settings }
    var s = settings
    for repo in repos {
        let key = settingsKey(repo, in: s)
        var r = s.repos[key] ?? RepoSettings()
        if new {
            guard r.autoMerge != true else { continue }
            r.autoMerge = true
            r.autoMergeByRule = true
        } else {
            if r.autoMergeByRule == true && r.autoMerge == true { r.autoMerge = nil }
            r.autoMergeByRule = nil
        }
        s.repos[key] = r
    }
    return s
}

/// Settings after `repo` joins a project: with the rule on it starts with auto-merge on, marked as the rule's.
public func addedRepoSettings(repo: String, settings: AppSettings, ruleOn: Bool) -> AppSettings {
    autoMergeRuleSettings(repos: [repo], settings: settings, old: false, new: ruleOn)
}

/// The key Settings already uses for `repo` in any spelling, else `repo` itself, so one repo never gets two entries.
private func settingsKey(_ repo: String, in s: AppSettings) -> String {
    if s.repos[repo] != nil { return repo }
    return s.repos.keys.sorted().first { $0.lowercased() == repo.lowercased() } ?? repo
}
