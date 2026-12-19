import Foundation

// CF-463: one list of a project's repos, used by the release on every merge, auto-merge and the lint.

/// The project's repos: those Add project… added for it, then config.json's repos whose business is the project's
/// (`businessOf`, else the added project's business). Each repo once, whatever its case, sorted without case.
/// `configRepos` maps config.json's "owner/name" to its business.
public func projectRepos(project: String, added: AddedProject?, configRepos: [String: String], businessOf: (String) -> String?) -> [String] {
    var repos: [String] = []
    func add(_ repo: String) {
        guard !repos.contains(where: { $0.lowercased() == repo.lowercased() }) else { return }
        repos.append(repo)
    }
    for repo in (added?.repos.keys).map(Array.init) ?? [] { add(repo) }
    if let business = (businessOf(project) ?? added?.business)?.trimmingCharacters(in: .whitespaces).lowercased(), !business.isEmpty {
        for (repo, b) in configRepos where b.trimmingCharacters(in: .whitespaces).lowercased() == business { add(repo) }
    }
    return repos.sorted { $0.lowercased() < $1.lowercased() }
}
