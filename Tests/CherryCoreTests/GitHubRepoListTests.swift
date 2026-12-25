import Foundation
import Testing
@testable import CherryCore

private final class FakeRunner: CommandRunner, @unchecked Sendable {
    var commands: [[String]] = []
    let answer: CommandResult

    init(out: String = "", err: String = "", status: Int32 = 0) {
        answer = CommandResult(status: status, out: out, err: err)
    }

    func run(_ args: [String], in dir: URL) -> CommandResult {
        commands.append(args)
        return answer
    }
}

private func withFakeGH(_ body: (ToolPaths, URL) throws -> Void) throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let executable = directory.appendingPathComponent("gh")
    let script = """
        #!/bin/sh
        [ "$PATH" = "${0%/*}:/bin" ] && [ "$GH_PROMPT_DISABLED" = 1 ] && [ "$GH_NO_UPDATE_NOTIFIER" = 1 ] || exit 1
        printf '[]'
        """
    try Data(script.utf8).write(to: executable)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
    try body(ToolPaths(roots: [directory.path]), executable)
}

private func repo(_ owner: String, _ name: String, archived: Bool = false) -> String {
    """
    {"full_name":"\(owner)/\(name)","owner":{"login":"\(owner)"},"name":"\(name)",
    "private":true,"archived":\(archived),"fork":true,"default_branch":"trunk","description":"Page boundary ][ inside a string"}
    """
}

@Suite struct GitHubRepoListTests {
    @Test(arguments: ["", "\n"])
    func loadsConcatenatedPagesOnce(_ pageSeparator: String) throws {
        try withFakeGH { tools, executable in
            let first = "[\(repo("acme", "web-app")),\(repo("acme", "archive", archived: true))]"
            let second = "[\(repo("collaborator", "shared")),\(repo("ACME", "WEB-APP"))]"
            let runner = FakeRunner(out: first + pageSeparator + second)
            let result = loadGitHubRepos(tools: tools, runner: runner)
            guard case .repos(let repos) = result else {
                Issue.record("Expected a list of repositories")
                return
            }
            #expect(runner.commands == [[executable.path, "api", "--paginate", "--include",
                "user/repos?per_page=100&affiliation=owner,collaborator,organization_member"]])
            #expect(repos.map(\.fullName) == ["acme/web-app", "collaborator/shared", "acme/archive"])
            let webApp = try #require(repos.first)
            #expect(webApp.owner == "acme")
            #expect(webApp.name == "web-app")
            #expect(webApp.isPrivate)
            #expect(webApp.isFork)
            #expect(webApp.defaultBranch == "trunk")
            #expect(repos.last?.isArchived == true)
            #expect(filterGitHubRepos(repos, query: "ÁCME  WÉB").map(\.fullName) == ["acme/web-app"])
            #expect(filterGitHubRepos(repos, query: " \n ") == repos)
            #expect(filterGitHubRepos(repos, query: "acme shared").isEmpty)
        }
    }

    @Test func acceptsSingleArrayAndUsesChildEnvironment() throws {
        try withFakeGH { tools, _ in
            #expect(loadGitHubRepos(tools: tools) == .repos([]))
        }
    }

    @Test func ghMissing() {
        let runner = FakeRunner()
        #expect(loadGitHubRepos(tools: ToolPaths(roots: []), runner: runner) == .ghMissing)
        #expect(runner.commands.isEmpty)
    }

    @Test(arguments: [
        CommandResult(status: 4, out: "", err: "To get started with GitHub CLI, please run:  gh auth login"),
        CommandResult(status: 1, out: "", err: "gh: Bad credentials (HTTP 401)")
    ])
    func authenticationFailed(_ response: CommandResult) throws {
        try withFakeGH { tools, _ in
            let runner = FakeRunner(out: response.out, err: response.err, status: response.status)
            #expect(loadGitHubRepos(tools: tools, runner: runner) == .notLoggedIn)
            #expect(runner.commands.count == 1)
        }
    }

    @Test func ssoWarningNamesOrganization() {
        let stderr = """
        gh: Resource protected by organization SAML enforcement. (HTTP 403)
        Authorize in your web browser: https://github.com/orgs/acme-labs/sso?authorization_request=sample
        """
        #expect(ssoHints(stderr: stderr) == ["acme-labs"])
        #expect(ssoHints(stderr: "See https://github.com/orgs/acme-labs/sso") == [])
    }

    @Test func requiredSSOExplainsTheOrganizationInBothLanguages() throws {
        try withFakeGH { tools, _ in
            let runner = FakeRunner(
                out: "HTTP/2.0 403 Forbidden\nX-Github-Sso: required; url=https://github.com/orgs/acme-labs/sso?authorization_request=sample\r\n\r\n{}",
                err: "gh: Resource protected by organization SAML enforcement. (HTTP 403)",
                status: 1
            )
            for (language, sentence, notice) in [
                ("en", "Could not load your repositories right now. Click Try again.",
                 "Allow access to the organization acme-labs on GitHub to see its repositories."),
                ("pt-BR", "Não foi possível carregar seus repositórios agora. Clique em Tentar de novo.",
                 "Permita o acesso à organização acme-labs no GitHub para ver seus repositórios."),
            ] {
                var logged: [String] = []
                let result = withCoreText(try catalogHook(language)) {
                    loadGitHubRepos(tools: tools, runner: runner, log: { logged.append($0) })
                }
                // CF-574 F1: the Try again sentence first, then the organization guidance, with nothing technical.
                #expect(result == .failed("\(sentence) \(notice)"))
                guard case .failed(let message) = result else { continue }
                #expect(message.contains(sentence))
                #expect(technicalWords(in: message) == [], "\(language): \(message)")
                #expect(logged == ["gh api user/repos failed with exit status 1"])
            }
        }
    }

    @Test("CF-574 falha sem número para a pessoa") func failureWithoutNumber() throws {
        try withFakeGH { tools, _ in
            let runner = FakeRunner(err: "gh: something broke", status: 1)
            var logged: [String] = []
            for (language, sentence) in [
                ("en", "Could not load your repositories right now. Click Try again."),
                ("pt-BR", "Não foi possível carregar seus repositórios agora. Clique em Tentar de novo."),
            ] {
                let result = withCoreText(try catalogHook(language)) {
                    loadGitHubRepos(tools: tools, runner: runner, log: { logged.append($0) })
                }
                #expect(result == .failed(sentence))
                #expect(!sentence.contains("1"))
                #expect(technicalWords(in: sentence) == [])
            }
            // The exit status goes only to the log, in English.
            #expect(logged == ["gh api user/repos failed with exit status 1", "gh api user/repos failed with exit status 1"])
        }
    }

    @Test("CF-574 every GitHubRepos text is plain in both languages") func plainCatalog() throws {
        let strings = try #require(try catalogStrings()["GitHubRepos"])
        for (key, entry) in strings {
            #expect(technicalWords(in: key) == [], "en: \(key)")
            let ptBR = try #require(plainValue(entry, "pt-BR"), "\(key) has no pt-BR")
            #expect(technicalWords(in: ptBR) == [], "pt-BR: \(ptBR)")
        }
    }

    @Test func rejectsAnUnreadableLaterPage() throws {
        try withFakeGH { tools, _ in
            let runner = FakeRunner(out: "[\(repo("acme", "web-app"))] [")
            // CF-574 F1: an unreadable list also shows the Try again sentence, in both languages.
            for (language, sentence) in [
                ("en", "Could not load your repositories right now. Click Try again."),
                ("pt-BR", "Não foi possível carregar seus repositórios agora. Clique em Tentar de novo."),
            ] {
                var logged: [String] = []
                let result = withCoreText(try catalogHook(language)) {
                    loadGitHubRepos(tools: tools, runner: runner, log: { logged.append($0) })
                }
                #expect(result == .failed(sentence))
                guard case .failed(let message) = result else { continue }
                #expect(technicalWords(in: message) == [], "\(language): \(message)")
                #expect(logged == ["gh api user/repos returned an unreadable repository list"])
            }
        }
    }

    @Test func partialResultsKeepTheReposAndReportSSO() throws {
        try withFakeGH { tools, _ in
            let headers = "HTTP/2.0 200 OK\nContent-Type: application/json\r\n"
            let stdout = headers + "X-Github-Sso: partial-results; organizations=123,456\r\n\r\n[\(repo("acme", "web-app"))]\n"
                + headers + "X-Github-Sso: partial-results; organizations=456\r\n\r\n[]"
            let runner = FakeRunner(out: stdout)
            var notices: [String] = []
            let result = withCoreText({ key, table in table == "GitHubRepos" ? "Tradução: " + key : key }) {
                loadGitHubRepos(tools: tools, runner: runner) { notices = $0 }
            }
            guard case .repos(let repos) = result else {
                Issue.record("Expected the accessible repositories")
                return
            }
            #expect(repos.map(\.fullName) == ["acme/web-app"])
            #expect(notices.count == 2)
            #expect(notices.allSatisfy { $0.hasPrefix("Tradução: ") })
            #expect(notices.first?.contains("123") == true)
            #expect(notices.last?.contains("456") == true)
            #expect(runner.commands.count == 1)
        }
    }
}
