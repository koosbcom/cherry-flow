import Foundation
import Testing
@testable import CherryCore

@Suite struct ProjectRepoSelectionTests {
    @Test("CF-545 selected repos persist with the project")
    func selectionPersists() throws {
        var step = ProjectStep9()
        try step.addGitHubRepo("orchard/web")
        try step.addGitHubRepo("orchard/tools")

        let saved = try reload(step)
        #expect(saved.selectedGitHubRepos == ["orchard/web", "orchard/tools"])
        #expect(saved.hasGitHubRepo("ORCHARD/Web"))
    }

    @Test("CF-545 unchecking removes the repo from the saved selection")
    func uncheckingPersists() throws {
        var step = ProjectStep9()
        step.githubRepos = ["orchard/web", "orchard/tools"]
        let actions = repoRemovalActions(repo: "orchard/web", project: "Garden", openCards: [], now: noon)
        try step.applyRepoRemoval("orchard/web", actions: actions)

        let saved = try reload(step)
        #expect(saved.selectedGitHubRepos == ["orchard/tools"])
        #expect(!saved.hasGitHubRepo("orchard/web"))
        #expect(saved.removedRepos == ["orchard/web": noon])
    }

    @Test("CF-545 an older project and a project with its last repo removed have an empty selection")
    func emptySelection() throws {
        var step = ProjectStep9()
        let older = try reload(step)
        #expect(older.selectedGitHubRepos.isEmpty)
        #expect(older.githubRepos == nil)

        try step.addGitHubRepo("orchard/web")
        let actions = repoRemovalActions(repo: "orchard/web", project: "Garden", openCards: [], now: noon)
        try step.applyRepoRemoval("orchard/web", actions: actions)
        let empty = try reload(step)
        #expect(empty.selectedGitHubRepos.isEmpty)
        #expect(empty.githubRepos == [])
    }

    @Test("CF-545 Settings opens Repos and the sheet shows the saved selection, empty state and GitHub search")
    func sheetWiring() throws {
        let settings = try sourceLines("Sources/CherryFlow/SettingsView.swift").joined(separator: "\n")
        #expect(settings.contains("model.openProjectRepos(project: project, host: .settings)"))
        #expect(!settings.contains("model.projectRepos(project)"))

        let sheet = try sourceLines("Sources/CherryFlow/AddRepoSheet.swift").joined(separator: "\n")
        #expect(sheet.contains("selectedRepos(step.selectedGitHubRepos"))
        #expect(sheet.contains(#"Text("No repos selected.", tableName: "ProjectRepos", bundle: .cherry)"#))
        #expect(sheet.contains("model.requestGitHubRepoRemoval(repo, project: draft.project)"))
        #expect(sheet.contains("GitHubRepoPicker("))
        #expect(sheet.contains("model.chooseGitHubRepo(repo, draft: d.id)"))
    }

    private func reload(_ step: ProjectStep9) throws -> ProjectStep9 {
        var settings = ProjectSettings(stages: [.prod])
        settings.step9 = step
        let data = try JSONEncoder().encode(settings)
        return try #require(JSONDecoder().decode(ProjectSettings.self, from: data).step9)
    }
}
