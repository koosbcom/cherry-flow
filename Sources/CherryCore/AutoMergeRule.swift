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

/// What `projectRepos(project:added:configRepos:businessOf:)` needs to list a project's repos.
public struct ProjectRepoInputs {
    public var added: AddedProject?
    /// config.json's "owner/name" to its business; a repo with no business is not in it.
    public var configRepos: [String: String]
    public var businessOf: (String) -> String?
    public init(added: AddedProject?, configRepos: [String: String], businessOf: @escaping (String) -> String?) {
        self.added = added; self.configRepos = configRepos; self.businessOf = businessOf
    }
}

/// CF-471: Settings after Save of Rules… takes `project`'s auto-merge from `old` to `new` (nil: no rules, so off), for the
/// repos `projectRepos` lists and no others, so a config.json repo with no business keeps its row as it is.
public func autoMergeRuleApply(project: String, old: ProjectRules?, new: ProjectRules?, settings: AppSettings, repos: ProjectRepoInputs) -> AppSettings {
    let list = projectRepos(project: project, added: repos.added, configRepos: repos.configRepos, businessOf: repos.businessOf)
    return autoMergeRuleSettings(repos: list, settings: settings, old: old?.autoMerge ?? false, new: new?.autoMerge ?? false)
}

/// The key Settings already uses for `repo` in any spelling, else `repo` itself, so one repo never gets two entries.
private func settingsKey(_ repo: String, in s: AppSettings) -> String {
    if s.repos[repo] != nil { return repo }
    return s.repos.keys.sorted().first { $0.lowercased() == repo.lowercased() } ?? repo
}
