import Foundation

public struct AddProjectFromGitHubError: LocalizedError, Sendable {
    public let message: String
    public var errorDescription: String? { message }
}

/// Draft the same editable sheet used by the interview, with one entry per selected repo.
public func addProjectSheet(from repos: [GitHubRepo], project: String, existing: ExistingProject = ExistingProject(),
                            owner: String? = nil) throws -> (sheet: ProjectSheet, steps: [SetupStep]) {
    guard !repos.isEmpty else {
        throw AddProjectFromGitHubError(message: coreText("Choose at least one GitHub repository.", table: "GitHubRepos"))
    }
    if let problem = groupNameProblem(project, .project) {
        throw AddProjectFromGitHubError(message: problem)
    }
    if project.contains("/") || project == "." || project == ".." || project.contains("\0") {
        throw AddProjectFromGitHubError(message: coreText("Use a project name that can name a workspace.", table: "GitHubRepos"))
    }
    var sheet = ProjectSheet(name: project, business: existing.business ?? normalizedBusiness(project))
    sheet.existing = existing
    sheet.vaultOwner = vaultOwner(repos: githubReposToSave(from: repos), override: owner)
    sheet.repos = repos.map { repo in
        SheetRepo(folder: "", github: repo.fullName, createRemote: false, baseBranch: repo.defaultBranch,
                  requireCi: false, needsRequiredCheck: false)
    }
    return (sheet, setupPlan(sheet))
}

public func githubReposToSave(from repos: [GitHubRepo]) -> [String] {
    repos.map(\.fullName)
}

public func githubReposToSave(from sheet: ProjectSheet, keeping previous: [String]) -> [String] {
    var seen = Set(previous.map { $0.lowercased() })
    return previous + sheet.repos.map(\.github).filter { seen.insert($0.lowercased()).inserted }
}
