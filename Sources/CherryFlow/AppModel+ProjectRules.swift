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

    /// After a rename, also on the sample board (its own file). A file that cannot be read stays as it is and the failure is
    /// said; the rename itself already happened.
    func moveRules(from old: String, to new: String) {
        do { try moveProjectRules(url: projectRulesFile, from: old, to: new) } catch { sayRulesNotUpdated(error) }
    }

    /// The name a renamed project is shown under, as CherryAgent's board now reads: a dispatcher project renamed back to its
    /// own name in other capitals is shown with its own spelling. The sample board, or a board that can't be read, keeps
    /// what the sidebar shows now, else the name typed.
    func confirmedProjectName(_ to: String) async -> String {
        let local = projectsWithAdded.first { sameName($0, to) } ?? to
        guard !sample, case .cherry = store, let reader = try? await trelloAccess().reader else { return local }
        let r = await Web.load(reader.board(), store: store)
        guard r.status == 200, let lists = try? decodeLists(r.data) else { return local }
        return lists.flatMap(\.cards).lazy.map { parseTitle($0.name).project }.first { sameName($0, to) } ?? local
    }

    /// After a delete only, also on the sample board (its own file).
    func dropRules(_ project: String) {
        do { try dropProjectRules(url: projectRulesFile, project: project) } catch { sayRulesNotUpdated(error) }
    }

    private func sayRulesNotUpdated(_ error: Error) {
        let why = (error as? ProjectRulesFileError)?.description ?? error.localizedDescription
        say(String(localized: "The project's rules were not updated: \(why)", table: "ProjectRules", bundle: .cherry))
    }
}
