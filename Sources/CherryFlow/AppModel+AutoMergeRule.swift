import CherryCore
import Foundation

// CF-469: where the project's auto-merge rule reacts to Rules… being saved. CF-471: it turns the project's repos on or off
// in settings.json, and a repo Add repo… adds later starts with the rule's value. Settings only: nothing asks `gh`.

extension AppModel {
    /// Called after a good save of `project`'s rules, with what the file held before and holds now (nil: no rules).
    func autoMergeRuleChanged(project: String, old: ProjectRules?, new: ProjectRules?) {
        guard (old?.autoMerge ?? false) != (new?.autoMerge ?? false) else { return }
        // setAppSettings also rewrites dispatcher-overrides.json.
        setAppSettings(autoMergeRuleApply(project: project, old: old, new: new, settings: appSettings, repos: autoMergeRepoInputs(project)))
    }

    /// After Add repo… registered `repos` for `project`: each starts with auto-merge on while the project's rule is on.
    /// Returns what refused the save (empty: saved, or nothing to do).
    @discardableResult func autoMergeRuleForAddedRepos(project: String, repos: [String]) -> [String] {
        guard autoMergeRule(project)?.autoMerge == true else { return [] }
        var s = appSettings
        for repo in repos { s = addedRepoSettings(repo: repo, settings: s, ruleOn: true) }
        guard s != appSettings else { return [] }
        return setAppSettings(s)
    }

    /// The project's rules as Rules… saved them, under its name or its one spelling in other capitals.
    private func autoMergeRule(_ project: String) -> ProjectRules? {
        let book = ProjectRulesBook.load(url: projectRulesFile)
        return book.rules[project] ?? projectRulesKeyToMatch(book, shown: project).flatMap { book.rules[$0] }
    }

    /// What `projectRepos` reads for `project`: its Add project… repos and config.json's repos with their business.
    private func autoMergeRepoInputs(_ project: String) -> ProjectRepoInputs {
        let added = step9ByProject.first { sameName($0.key, project) }?.value.added
        let config = sample ? [:] : configData.map { CherryCore.configRepoBusinesses(config: $0) } ?? [:]
        return ProjectRepoInputs(added: added, configRepos: config, businessOf: projectBusiness())
    }
}
