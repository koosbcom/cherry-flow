import Foundation

/// Seed an older project's list from the same sources that already describe its repos.
public func migrateGitHubRepos(project: String, step: ProjectStep9, added: AddedProject?, configRepos: [String: String],
                               businessOf: (String) -> String?, now: Date) -> ProjectStep9 {
    guard step.githubRepos == nil else { return step }
    var migrated = step
    migrated.githubRepos = projectRepos(project: project, added: added, configRepos: configRepos, businessOf: businessOf)
    migrated.githubReposMigratedAt = now
    return migrated
}

public enum GitHubRepoEditError: LocalizedError, Equatable, Sendable {
    case invalidName(String)
    case duplicate(String)
    case notFound(String)

    public var errorDescription: String? {
        switch self {
        case .invalidName(let repo):
            return coreText("Use a GitHub owner/name for %@.", table: "ProjectGitHubRepos", repo)
        case .duplicate(let repo):
            return coreText("%@ is already listed for this project.", table: "ProjectGitHubRepos", repo)
        case .notFound(let repo):
            return coreText("%@ is not listed for this project.", table: "ProjectGitHubRepos", repo)
        }
    }
}

extension ProjectStep9 {
    public var selectedGitHubRepos: [String] { githubRepos ?? [] }

    public func hasGitHubRepo(_ repo: String) -> Bool {
        selectedGitHubRepos.contains { sameGitHubRepo($0, repo) }
    }

    public mutating func addGitHubRepo(_ repo: String) throws {
        try validateGitHubRepo(repo)
        guard !hasGitHubRepo(repo) else { throw GitHubRepoEditError.duplicate(repo) }
        githubRepos = selectedGitHubRepos + [repo]
    }

    public mutating func replaceGitHubRepo(old: String, new: String) throws {
        try validateGitHubRepo(old)
        try validateGitHubRepo(new)
        guard var repos = githubRepos, let index = repos.firstIndex(where: { sameGitHubRepo($0, old) }) else {
            throw GitHubRepoEditError.notFound(old)
        }
        guard !repos.indices.contains(where: { $0 != index && sameGitHubRepo(repos[$0], new) }) else {
            throw GitHubRepoEditError.duplicate(new)
        }
        repos[index] = new
        githubRepos = repos
    }

    public mutating func removeGitHubRepo(_ repo: String) throws {
        try validateGitHubRepo(repo)
        guard var repos = githubRepos, let index = repos.firstIndex(where: { sameGitHubRepo($0, repo) }) else {
            throw GitHubRepoEditError.notFound(repo)
        }
        repos.remove(at: index)
        githubRepos = repos
    }
}

func validateGitHubRepo(_ repo: String) throws {
    guard let match = repo.wholeMatch(of: /([a-zA-Z0-9]+(?:-[a-zA-Z0-9]+)*)\/([a-zA-Z0-9_.-]{1,100})/),
          match.1.count <= 39, match.2 != ".", match.2 != "..", !match.2.lowercased().hasSuffix(".git") else {
        throw GitHubRepoEditError.invalidName(repo)
    }
}

private func sameGitHubRepo(_ lhs: String, _ rhs: String) -> Bool {
    lhs.lowercased() == rhs.lowercased()
}

/// Pass tasks from the open board snapshot, which already excludes archived cards.
public func openCards(of repo: String, cards: [TaskItem]) -> [String] {
    cards.compactMap { card in
        guard card.list != .done, let primary = card.cardRepo, sameGitHubRepo(primary, repo) else { return nil }
        return card.id
    }
}

public func repoRemovedNote(repo: String, project: String) -> String {
    "Repository \(repo) was removed from project \(project). Work on this card is paused."
}
