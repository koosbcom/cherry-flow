import Foundation
#if canImport(os)
import os
#endif

public struct GitHubRepo: Decodable, Equatable, Sendable {
    public let fullName: String
    public let owner: String
    public let name: String
    public let isPrivate: Bool
    public let isArchived: Bool
    public let isFork: Bool
    public let defaultBranch: String

    private enum CodingKeys: String, CodingKey {
        case fullName = "full_name"
        case owner, name
        case isPrivate = "private"
        case isArchived = "archived"
        case isFork = "fork"
        case defaultBranch = "default_branch"
    }

    private enum OwnerKeys: String, CodingKey {
        case login
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        fullName = try values.decode(String.self, forKey: .fullName)
        owner = try values.nestedContainer(keyedBy: OwnerKeys.self, forKey: .owner).decode(String.self, forKey: .login)
        name = try values.decode(String.self, forKey: .name)
        isPrivate = try values.decode(Bool.self, forKey: .isPrivate)
        isArchived = try values.decode(Bool.self, forKey: .isArchived)
        isFork = try values.decode(Bool.self, forKey: .isFork)
        defaultBranch = try values.decode(String.self, forKey: .defaultBranch)
    }
}

public enum GitHubRepoListResult: Equatable, Sendable {
    case repos([GitHubRepo])
    case ghMissing
    case notLoggedIn
    case failed(String)
}

/// Load once per picker opening. Successful loads send any SSO notices alongside the available repos; a failure puts them after the Try again sentence.
/// `log` gets the technical detail in English; the person only sees the plain sentence.
public func loadGitHubRepos(
    tools: ToolPaths,
    runner: (any CommandRunner)? = nil,
    onSSOHints: ([String]) -> Void = { _ in },
    log: (String) -> Void = logGitHubRepoProblem
) -> GitHubRepoListResult {
    guard let gh = tools.gh else { return .ghMissing }
    let runner = runner ?? ProcessRunner(environment: tools.childEnvironment())
    let result = runner.run([
        gh, "api", "--paginate", "--include",
        "user/repos?per_page=100&affiliation=owner,collaborator,organization_member"
    ], in: defaultHome)

    if result.status == 4 || (result.status != 0 && result.err.contains("(HTTP 401)")) {
        return .notLoggedIn
    }

    var ssoHeaders: [String] = []
    let repos = decodeRepoPages(result.out, ssoHeaders: &ssoHeaders)
    let notices = ssoNotices(stderr: result.err, headers: ssoHeaders)
    // Every failure leads with the same Try again sentence; organization access guidance follows it, technical detail only goes to the log.
    let failed = GitHubRepoListResult.failed(([
        coreText("Could not load your repositories right now. Click Try again.", table: "GitHubRepos")
    ] + notices).joined(separator: " "))
    guard result.status == 0 else {
        log("gh api user/repos failed with exit status \(result.status)")
        return failed
    }
    guard let repos else {
        log("gh api user/repos returned an unreadable repository list")
        return failed
    }
    if !notices.isEmpty { onSSOHints(notices) }

    var seen = Set<String>()
    return .repos(repos.filter { seen.insert($0.fullName.lowercased()).inserted }.sorted {
        if $0.isArchived != $1.isArchived { return !$0.isArchived }
        return $0.fullName.lowercased() < $1.fullName.lowercased()
    })
}

/// Writes to the system log on Apple platforms, where Console shows it; elsewhere it is dropped.
public func logGitHubRepoProblem(_ message: String) {
    #if canImport(os)
    Logger(subsystem: "app.cherryflow.mac", category: "github-repos").error("\(message, privacy: .public)")
    #endif
}

/// Match every whitespace-separated term against owner/name without reloading GitHub.
public func filterGitHubRepos(_ repos: [GitHubRepo], query: String) -> [GitHubRepo] {
    let locale = Locale(identifier: "en_US_POSIX")
    let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
    let terms = query.folding(options: options, locale: locale).split(whereSeparator: \.isWhitespace)
    guard !terms.isEmpty else { return repos }
    return repos.filter { repo in
        let name = repo.fullName.folding(options: options, locale: locale)
        return terms.allSatisfy { name.contains($0) }
    }
}

/// Extract organization slugs from SAML warnings without returning the authorization URLs.
public func ssoHints(stderr: String) -> [String] {
    guard hasSAMLWarning(stderr) else { return [] }
    let namedOrganization = #"['"]([a-z0-9-]+)['"]\s+organization\b|\borganization\s+['"]([a-z0-9-]+)['"]"#
    return uniqueOrganizations(organizationsInSSOURLs(stderr) + organizationMatches(namedOrganization, in: stderr))
}

private func hasSAMLWarning(_ stderr: String) -> Bool {
    stderr.range(of: #"(?<!/)\b(?:SAML|SSO)\b"#, options: [.regularExpression, .caseInsensitive]) != nil
}

private func organizationsInSSOURLs(_ text: String) -> [String] {
    let pattern = #"/orgs/([a-z0-9-]+)/sso(?=[?\s"'<>]|$)"#
    return organizationMatches(pattern, in: text)
}

private func organizationMatches(_ pattern: String, in text: String) -> [String] {
    let regex = try! NSRegularExpression(pattern: pattern, options: .caseInsensitive)
    return regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).flatMap { match in
        (1..<match.numberOfRanges).compactMap { Range(match.range(at: $0), in: text).map { String(text[$0]) } }
    }
}

private func uniqueOrganizations(_ organizations: [String]) -> [String] {
    var seen = Set<String>()
    return organizations.filter { seen.insert($0.lowercased()).inserted }
}

private func ssoNotices(stderr: String, headers: [String]) -> [String] {
    let required = headers.filter { $0.lowercased().hasPrefix("required;") }
    let organizations = uniqueOrganizations(ssoHints(stderr: stderr) + required.flatMap { organizationsInSSOURLs($0) })
    var notices = organizations.map {
        coreText("Allow access to the organization %@ on GitHub to see its repositories.", table: "GitHubRepos", $0)
    }

    let partial = headers.filter { $0.lowercased().hasPrefix("partial-results") }
    let ids = partial.flatMap { header -> [String] in
        guard let marker = header.range(of: "organizations=", options: .caseInsensitive) else { return [] }
        return header[marker.upperBound...].prefix { $0 != ";" }.split(separator: ",").compactMap {
            let id = $0.trimmingCharacters(in: .whitespaces)
            return !id.isEmpty && id.utf8.allSatisfy { (48...57).contains($0) } ? id : nil
        }
    }
    for id in uniqueOrganizations(ids) {
        notices.append(coreText(
            "Allow access to the organization with ID %@ on GitHub to see its repositories.", table: "GitHubRepos", id
        ))
    }
    if notices.isEmpty && (hasSAMLWarning(stderr) || !required.isEmpty || !partial.isEmpty) {
        notices.append(coreText(
            "Allow access to your organizations on GitHub to see their repositories.", table: "GitHubRepos"
        ))
    }
    return notices
}

private func decodeRepoPages(_ output: String, ssoHeaders: inout [String]) -> [GitHubRepo]? {
    var remaining = output.utf8[...]
    var repos: [GitHubRepo] = []
    var decodedPage = false
    let decoder = JSONDecoder()
    while true {
        remaining = remaining.drop(while: isJSONWhitespace)
        guard !remaining.isEmpty else { return decodedPage ? repos : nil }

        if remaining.starts(with: "HTTP/".utf8) {
            guard readRepoResponseHeaders(&remaining, ssoHeaders: &ssoHeaders) else { return nil }
            remaining = remaining.drop(while: isJSONWhitespace)
        }

        guard let end = repoPageEnd(remaining), let page = try? decoder.decode([GitHubRepo].self, from: Data(remaining[...end])) else {
            return nil
        }
        decodedPage = true
        repos.append(contentsOf: page)
        remaining = remaining[remaining.index(after: end)...]
    }
}

private func isJSONWhitespace(_ byte: UInt8) -> Bool {
    byte == 32 || byte == 9 || byte == 10 || byte == 13
}

private func readRepoResponseHeaders(_ remaining: inout String.UTF8View.SubSequence, ssoHeaders: inout [String]) -> Bool {
    while let newline = remaining.firstIndex(of: UInt8(ascii: "\n")) {
        let line = String(decoding: remaining[..<newline], as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        remaining = remaining[remaining.index(after: newline)...]
        if line.isEmpty { return true }
        let field = "x-github-sso:"
        if line.lowercased().hasPrefix(field) {
            ssoHeaders.append(line.dropFirst(field.count).trimmingCharacters(in: .whitespaces))
        }
    }
    return false
}

/// Skip strings so a literal "][" in a repository description cannot split the page.
private func repoPageEnd(_ bytes: String.UTF8View.SubSequence) -> String.Index? {
    guard bytes.first == UInt8(ascii: "[") else { return nil }
    var depth = 0
    var inString = false
    var escaped = false
    for index in bytes.indices {
        let byte = bytes[index]
        if inString {
            if escaped { escaped = false } else if byte == UInt8(ascii: "\\") { escaped = true } else if byte == UInt8(ascii: "\"") { inString = false }
            continue
        }
        switch byte {
        case UInt8(ascii: "\""): inString = true
        case UInt8(ascii: "["): depth += 1
        case UInt8(ascii: "]"):
            depth -= 1
            if depth == 0 { return index }
        default: break
        }
    }
    return nil
}
