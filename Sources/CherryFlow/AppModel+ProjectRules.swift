import CherryCore
import Foundation

// CF-413: the Rules… sheet of one project and the rules file following renames and deletes. Every decision is in
// CherryCore (ProjectRulesScreen, moveProjectRules, dropProjectRules); this only opens, saves and closes.

extension AppModel {
    /// The rules file. The sample board keeps its own under the temporary folder, so trying it never touches real rules.
    var projectRulesFile: URL {
        // The sample's file sits where the real one would under a throwaway home in the temporary folder.
        projectRulesURL(home: sample ? FileManager.default.temporaryDirectory.appendingPathComponent("cherry-flow-sample")
                                     : FileManager.default.homeDirectoryForCurrentUser)
    }

    /// The hover card of `project`, read from the file each time it opens.
    func projectCard(_ project: String) -> HoverCardContent {
        reconcileRulesKey(project)
        let mine = snapshot.tasks.filter { $0.project == project }
        let config = sample ? [:] : configData.map { CherryCore.configRepoBusinesses(config: $0) } ?? [:]
        // Repos another project is adding (Add project…) are its own, as `projectRepoSources` counts them.
        let me = normalizedBusiness(project)
        let elsewhere = Set(step9ByProject.filter { normalizedBusiness($0.key) != me && $0.value.added?.building == true }
            .flatMap { $0.value.added?.repos.keys.map { $0 } ?? [] })
        let repos = hoverCardRepos(projectRepos(project), cardRepos: hoverCardCardRepos(mine), configRepos: config,
                                   business: projectBusiness()(project), addedElsewhere: elsewhere)
        return projectHoverCard(project: project, rules: ProjectRulesBook.load(url: projectRulesFile)[project],
                                canEdit: canEditGroup(project: project), canCredentials: canOpenCredentials,
                                canAddRepo: canAddRepo(project: project),
                                repos: repos, folders: hoverCardFolders(projectFolders(project)),
                                activeCards: hoverCardActiveCards(snapshot.tasks, project: project, boardLoaded: loaded))
    }

    /// Carries out what the card's action decided.
    func runProjectCardEffect(_ effect: ProjectCardEffect) {
        switch effect {
        case .openRules(let p): openProjectRules(project: p)
        case .openCredentials(let p): openCredentials(project: p)
        case .addRepo(let p): openAddRepoFromMain(project: p)
        case .rename(let p): groupEdit = .renameProject(p)
        case .delete(let p): groupEdit = .deleteProject(p)
        }
    }

    func openProjectRules(project: String) {
        reconcileRulesKey(project)
        var screen = ProjectRulesScreen(project: project, url: projectRulesFile)
        screen.load()
        projectRulesScreen = screen
    }

    func closeProjectRules() { projectRulesScreen = nil }

    /// Saves and keeps the sheet open on a problem; closes it once the file holds the draft.
    /// CF-469: after a good save, each rule that reacts to a save is told the project's rules before and after, auto-merge
    /// first, then lint. Each lives in its own file, so their cards change only that file.
    func saveProjectRules() {
        guard var screen = projectRulesScreen else { return }
        let project = screen.project
        let old = ProjectRulesBook.load(url: projectRulesFile)[project]
        screen.save(now: Date())
        projectRulesScreen = screen
        guard screen.problem == nil else { return }
        let new = ProjectRulesBook.load(url: projectRulesFile)[project]
        closeProjectRules()
        autoMergeRuleChanged(project: project, old: old, new: new)
        lintRuleChanged(project: project, old: old, new: new)
    }

    /// After a rename, also on the sample board (its own file). A file that cannot be read stays as it is and the failure is
    /// said; the rename itself already happened.
    /// The source is the exact key, else its one spelling in other capitals (rules not yet matched to the row); the
    /// destination is the name typed.
    func moveRules(from old: String, to new: String) {
        let source = projectRulesKeyToMatch(ProjectRulesBook.load(url: projectRulesFile), shown: old) ?? old
        do { try moveProjectRules(url: projectRulesFile, from: source, to: new) } catch { sayRulesNotUpdated(error) }
    }

    /// After a delete only, also on the sample board (its own file): the project's key and any spelled in other capitals.
    func dropRules(_ project: String) {
        let keys = Set(projectRulesKeysToDrop(ProjectRulesBook.load(url: projectRulesFile), project: project) + [project])
        do { for key in keys.sorted() { try dropProjectRules(url: projectRulesFile, project: key) } } catch { sayRulesNotUpdated(error) }
    }

    /// Puts the rules under the spelling the row shows, when the file has them under one other spelling of it. A file that
    /// cannot be written stays as it is and the failure is said.
    private func reconcileRulesKey(_ project: String) {
        guard let key = projectRulesKeyToMatch(ProjectRulesBook.load(url: projectRulesFile), shown: project) else { return }
        do { try moveProjectRules(url: projectRulesFile, from: key, to: project) } catch { sayRulesNotUpdated(error) }
    }

    private func sayRulesNotUpdated(_ error: Error) {
        let why = (error as? ProjectRulesFileError)?.description ?? error.localizedDescription
        say(String(localized: "The project's rules were not updated: \(why)", table: "ProjectRules", bundle: .cherry))
    }
}
