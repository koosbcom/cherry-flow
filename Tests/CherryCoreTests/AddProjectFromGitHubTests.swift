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
