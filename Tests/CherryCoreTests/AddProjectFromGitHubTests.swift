import Foundation
import Testing
@testable import CherryCore

@Suite struct AddProjectFromGitHubTests {
    @Test func selectedReposBecomeASheetWithoutLocalFolders() throws {
        let repos = try JSONDecoder().decode([GitHubRepo].self, from: Data("""
        [
          {"full_name":"example/web","owner":{"login":"example"},"name":"web",
           "private":true,"archived":false,"fork":false,"default_branch":"trunk"},
          {"full_name":"example/api","owner":{"login":"example"},"name":"api",
           "private":false,"archived":true,"fork":true,"default_branch":"develop"}
        ]
        """.utf8))
        let result = try addProjectSheet(from: repos, project: "Example")
        let added = addedProject(from: result.sheet, settings: AppSettings(), configPicks: [:])
        #expect(result.sheet.repos.map(\.github) == ["example/web", "example/api"])
        #expect(added.repos.count == 2)
        #expect(added.repos["example/web"]?.localPath == "")
        #expect(added.repos["example/api"]?.localPath == "")
        #expect(added.repos["example/web"]?.baseBranch == "trunk")
        #expect(added.repos["example/api"]?.baseBranch == "develop")
        #expect(result.steps.map(\.kind) == [.settings, .vault, .t3Workspace, .dispatcher, .onboardingCards, .starterNote])
        #expect(githubReposToSave(from: repos) == ["example/web", "example/api"])
        var settings = ProjectStep9()
        settings.githubRepos = githubReposToSave(from: result.sheet, keeping: ["EXAMPLE/web", "example/worker"])
        let reloaded = try JSONDecoder().decode(ProjectStep9.self, from: JSONEncoder().encode(settings))
        #expect(reloaded.githubRepos == ["EXAMPLE/web", "example/worker", "example/api"])
    }

    @Test(arguments: ["AddProjectView", "GitHubRepoPicker"])
    func pickerAndAddProjectTextAreLocalized(_ file: String) throws {
        let lines = try sourceLines("Sources/CherryFlow/\(file).swift")
        #expect(unlocalizedLiterals(in: lines).isEmpty)
        #expect(untranslatedSentences(in: lines, allow: "AddProject").isEmpty)
    }

    @Test func dispatcherAcceptsAnEmptyLocalPathForARegisteredRepo() {
        var repo = AddedRepo(business: "example", t3Project: "example-workspace", localPath: "", baseBranch: "main",
                             requireCi: false, builder: ResolvedPick(provider: "codex", model: "builder"),
                             verifier: ResolvedPick(provider: "claudeAgent", model: "verifier"))
        #expect(repoProblems("example/web", repo, configRepos: [], configTaken: [], others: []).isEmpty)
        repo.localPath = "relative/path"
        #expect(!repoProblems("example/web", repo, configRepos: [], configTaken: [], others: []).isEmpty)
    }

    @Test func emptySelectionExplainsHowToContinue() {
        do {
            _ = try addProjectSheet(from: [], project: "Example")
            Issue.record("Expected an empty selection to be refused")
        } catch {
            #expect(error.localizedDescription == "Choose at least one GitHub repository.")
        }
    }
}
