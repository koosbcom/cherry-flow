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
        projectHoverCard(project: project, rules: ProjectRulesBook.load(url: projectRulesFile)[project],
                         canEdit: canEditGroup(project: project), canCredentials: canOpenCredentials)
    }

    /// Carries out what the card's action decided.
    func runProjectCardEffect(_ effect: ProjectCardEffect) {
        switch effect {
        case .openRules(let p): openProjectRules(project: p)
        case .openCredentials(let p): openCredentials(project: p)
        case .rename(let p): groupEdit = .renameProject(p)
        case .delete(let p): groupEdit = .deleteProject(p)
        }
    }

    func openProjectRules(project: String) {
        var screen = ProjectRulesScreen(project: project, url: projectRulesFile)
        screen.load()
        projectRulesScreen = screen
    }

    func closeProjectRules() { projectRulesScreen = nil }

    /// Saves and keeps the sheet open on a problem; closes it once the file holds the draft.
    func saveProjectRules() {
        guard var screen = projectRulesScreen else { return }
        screen.save(now: Date())
        projectRulesScreen = screen
        if screen.problem == nil { closeProjectRules() }
    }

    /// After a rename. A file that cannot be read stays as it is; the rename itself already happened.
    func moveRules(from old: String, to new: String) {
        guard !sample else { return }
        do { try moveProjectRules(url: projectRulesFile, from: old, to: new) } catch { sayRulesNotUpdated(error) }
    }

    /// After a delete, or the old name's entry once a rename moved it (then nothing is left to drop).
    func dropRules(_ project: String) {
        guard !sample else { return }
        do { try dropProjectRules(url: projectRulesFile, project: project) } catch { sayRulesNotUpdated(error) }
    }

    private func sayRulesNotUpdated(_ error: Error) {
        let why = (error as? ProjectRulesFileError)?.description ?? error.localizedDescription
        say(String(localized: "The project's rules were not updated: \(why)", table: "ProjectRules", bundle: .cherry))
    }
}
