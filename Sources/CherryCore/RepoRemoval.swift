import Foundation

public struct RepoRemovalAlert: Equatable, Sendable {
    public let message: String
}

public func repoRemovalAlert(repo: String, openCards: [String]) -> RepoRemovalAlert? {
    let count = Set(openCards).count
    guard count > 0 else { return nil }
    let message = count == 1 ? coreText("%lld open card uses %@", table: "ProjectRepos", count, repo)
                             : coreText("%lld open cards use %@", table: "ProjectRepos", count, repo)
    return RepoRemovalAlert(message: message)
}

public enum RepoRemovalAction: Equatable, Sendable {
    case removeFromProject
    case removeFromAdded
    case markRemoved(Date)
    case comment(String, String)
}

public func repoRemovalActions(repo: String, project: String, openCards: [String], now: Date) -> [RepoRemovalAction] {
    let note = repoRemovedNote(repo: repo, project: project)
    var seen: Set<String> = []
    return [.removeFromProject, .removeFromAdded, .markRemoved(now)]
        + openCards.filter { seen.insert($0).inserted }.map { .comment($0, note) }
}

public struct RepoRemovalNotice: Codable, Equatable, Hashable, Sendable {
    public let card: String
    public let text: String
    public let socket: String?

    public init(card: String, text: String, socket: String? = nil) {
        self.card = card
        self.text = text
        self.socket = socket
    }
}

extension ProjectStep9 {
    public mutating func applyRepoRemoval(_ repo: String, actions: [RepoRemovalAction], socket: String? = nil) throws {
        let key = repo.lowercased()
        for action in actions {
            switch action {
            case .removeFromProject:
                if githubRepos?.contains(where: { $0.lowercased() == key }) == true { try removeGitHubRepo(repo) }
            case .removeFromAdded:
                if var registered = added {
                    registered.repos = registered.repos.filter { $0.key.lowercased() != key }
                    added = registered
                }
            case .markRemoved(let date):
                var removed = removedRepos ?? [:]
                if removed[key] == nil { removed[key] = date }
                removedRepos = removed
            case .comment(let card, let text):
                let notice = RepoRemovalNotice(card: card, text: text, socket: socket)
                var pending = pendingRepoRemovalNotices ?? []
                if !pending.contains(notice) { pending.append(notice) }
                pendingRepoRemovalNotices = pending
            }
        }
    }
}
