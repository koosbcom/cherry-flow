import Foundation
import Testing
@testable import CherryCore

@Suite struct AgentProvidersTests {
    @Test func findsExecutableWithEmptyPath() throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let binary = home.appendingPathComponent(".local/bin/claude")
        try FileManager.default.createDirectory(at: binary.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\n".utf8).write(to: binary)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
        #expect(locateAgentCLI(.claudeAgent, home: home.path, path: "") == binary.path)
    }

    @Test func searchesInOrder() {
        var searched: [String] = []
        let found = locateAgentCLI(.antigravity, home: "/invented///", path: ":/extra/:/other") { candidate in
            searched.append(candidate)
            return candidate == "/extra/agy"
        }
        #expect(found == "/extra/agy")
        #expect(searched == [
            "/invented/Library/Application Support/Cherry Flow/tools/bin/agy", "/invented/.local/bin/agy", "/opt/homebrew/bin/agy", "/usr/local/bin/agy",
            "/invented/.npm-global/bin/agy", "/extra/agy",
        ])
    }

    @Test(arguments: AgentProvider.allCases)
    func sanitizesEnvironment(provider: AgentProvider) {
        let removed = [
            "ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN", "CLAUDE_CODE_USE_BEDROCK", "CLAUDE_CODE_USE_VERTEX",
            "CLAUDE_CODE_USE_FOUNDRY", "CLAUDE_CODE_OAUTH_TOKEN", "OPENAI_API_KEY", "CODEX_API_KEY", "GEMINI_API_KEY", "GOOGLE_API_KEY",
            "CLAUDE_CODE_RETRY_WATCHDOG",
        ]
        var base = Dictionary(uniqueKeysWithValues: removed.map { ($0, "invented") })
        base["HOME"] = "/invented"
        base["PATH"] = "/usr/local/bin:/other"
        base["LANG"] = "en_US.UTF-8"
        let environment = agentChildEnvironment(base: base, provider: provider)
        for name in removed.dropLast() {
            #expect(environment[name] == nil)
        }
        #expect(environment["CLAUDE_CODE_RETRY_WATCHDOG"] == (provider == .claudeAgent ? "1" : nil))
        #expect(environment["PATH"] == "/invented/Library/Application Support/Cherry Flow/tools/bin:/invented/.local/bin:/opt/homebrew/bin:/usr/local/bin:/invented/.npm-global/bin:/other:/usr/bin")
        #expect(environment["LANG"] == "en_US.UTF-8")
    }

    @Test("S1 recognizes Claude subscription and API login")
    func claudeLogin() throws {
        #expect(loginState(provider: .claudeAgent, statusOutput: try fixture("claude-subscription.json"), exitCode: 0) == .connected)
        #expect(loginState(provider: .claudeAgent, statusOutput: try fixture("claude-signed-out.json"), exitCode: 1) == .signedOut)
        #expect(loginState(provider: .claudeAgent, statusOutput: try fixture("claude-signed-out.json"), exitCode: 0) == .signedOut)
        #expect(loginState(provider: .claudeAgent, statusOutput: #"{"loggedIn":false,"authMethod":null}"#, exitCode: 0) == .signedOut)
        #expect(loginState(provider: .claudeAgent, statusOutput: try fixture("claude-api-key.json"), exitCode: 0) == .apiKeyLogin)
        #expect(loginState(provider: .claudeAgent, statusOutput: #"{"loggedIn":true,"authMethod":"api_key_helper"}"#, exitCode: 0) == .apiKeyLogin)
    }

    @Test(arguments: ["invented private output", #"{"loggedIn":true}"#, #"{"loggedIn":true,"authMethod":"invented private output"}"#])
    func unknownClaudeLoginUsesFixedMessage(output: String) {
        #expect(loginState(provider: .claudeAgent, statusOutput: output, exitCode: 0) == .unknown("Could not determine the CLI login method."))
    }

    @Test func codexAndAntigravityLogin() throws {
        #expect(loginState(provider: .codex, statusOutput: try fixture("codex-subscription.txt"), exitCode: 0) == .connected)
        #expect(loginState(provider: .codex, statusOutput: try fixture("codex-api-key.txt"), exitCode: 0) == .apiKeyLogin)
        #expect(loginState(provider: .codex, statusOutput: try fixture("codex-signed-out.txt"), exitCode: 1) == .signedOut)
        #expect(loginState(provider: .antigravity, statusOutput: try fixture("agy-subscription.txt"), exitCode: 0) == .connected)
        #expect(loginState(provider: .antigravity, statusOutput: try fixture("agy-signed-out.txt"), exitCode: 1) == .signedOut)
        #expect(loginState(provider: .antigravity, statusOutput: "invented private output", exitCode: 2) == .unknown("Could not determine the CLI login method."))
    }

    @Test func buildsProviderArguments() {
        #expect(AgentProvider.claudeAgent.versionArguments == ["--version"])
        #expect(AgentProvider.claudeAgent.statusArguments == ["auth", "status", "--json"])
        #expect(AgentProvider.claudeAgent.loginArguments == ["auth", "login"])
        #expect(AgentProvider.codex.statusArguments == ["login", "status"])
        #expect(AgentProvider.codex.loginArguments == ["login"])
        #expect(AgentProvider.antigravity.statusArguments == ["login", "--status"])
        #expect(AgentProvider.antigravity.loginArguments == ["login"])
    }

    @Test func installersUseOnlyOfficialScripts() {
        #expect(agentInstallCommand(.claudeAgent) == ["/bin/bash", "-o", "pipefail", "-c", "/usr/bin/curl -fsSL https://claude.ai/install.sh | /bin/bash"])
        #expect(agentInstallCommand(.antigravity) == ["/bin/bash", "-o", "pipefail", "-c", "/usr/bin/curl -fsSL https://antigravity.google/cli/install.sh | /bin/bash"])
        // Codex comes from its GitHub release through installRelease, never npm or Homebrew.
        #expect(agentInstallCommand(.codex) == nil)
        #expect(AgentProvider.allCases.map(\.managedTool) == [.claude, .codex, .agy])
    }

    @Test func claudeVersionGate() {
        #expect(agentVersionIssue(.claudeAgent, versionOutput: "2.1.347 (Claude Code)")?.contains("2.1.348") == true)
        #expect(agentVersionIssue(.claudeAgent, versionOutput: "2.1.348 (Claude Code)") == nil)
        #expect(agentVersionIssue(.claudeAgent, versionOutput: "2.1.348-beta.1") != nil)
        #expect(agentVersionIssue(.codex, versionOutput: "codex-cli 0.179.9")?.contains("0.180.0") == true)
        #expect(agentVersionIssue(.codex, versionOutput: "codex-cli 0.180.0") == nil)
        #expect(agentNeedsUpdate(.codex, versionOutput: "codex-cli 0.100.0"))
        #expect(!agentNeedsUpdate(.claudeAgent, versionOutput: "2.1.400 (Claude Code)"))
        #expect(!agentNeedsUpdate(.antigravity, versionOutput: ""))
        #expect(agentVersionIssue(.antigravity, versionOutput: "1.0.0") == nil)
    }

    @Test func detectsSettingsRisksWithoutValues() throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let settings = home.appendingPathComponent(".claude/settings.json")
        try FileManager.default.createDirectory(at: settings.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"apiKeyHelper":"invented-private-helper"}"#.utf8).write(to: settings)
        let risks = apiKeyRisks(provider: .claudeAgent, home: home.path)
        #expect(risks.count == 1)
        #expect(risks.first?.contains("apiKeyHelper") == false)
        #expect(risks.first?.contains("invented-private-helper") == false)

        let agySettings = home.appendingPathComponent(".gemini/antigravity-cli/settings.json")
        try FileManager.default.createDirectory(at: agySettings.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"modelProvider":"gemini","ignored":"invented-private-setting"}"#.utf8).write(to: agySettings)
        #expect(apiKeyRisks(provider: .antigravity, home: home.path).count == 1)
        #expect(apiKeyRisks(provider: .codex, home: home.path).isEmpty)
    }

    #if os(macOS) || os(Linux)
    @Test func lineProcessReadsWritesAndInterrupts() async throws {
        let script = """
        trap 'printf "interrupted\\n"; exit 42' INT
        printf 'first\nsecond\r\n'
        IFS= read -r reply
        printf '%s\n' "$reply"
        for tick in 1 2 3 4 5; do /bin/sleep 1; done
        exit 99
        """
        let child = try LineProcess(executable: "/bin/sh", arguments: ["-c", script])
        var lines = child.lines.makeAsyncIterator()
        #expect(await lines.next() == "first")
        #expect(await lines.next() == "second")
        try child.writeLine("third")
        #expect(await lines.next() == "third")
        child.interrupt()
        #expect(await lines.next() == "interrupted")
        #expect(await lines.next() == nil)
        #expect(await child.waitForExit() == 42)
    }

    @Test func lineProcessDrainsOutputAndHandlesClosedInput() async throws {
        let child = try LineProcess(executable: "/bin/sh", arguments: ["-c", "printf '%s' 'última linha'"])
        #expect(await child.waitForExit() == 0)
        var lines = child.lines.makeAsyncIterator()
        #expect(await lines.next() == "última linha")
        #expect(await lines.next() == nil)
        #expect(throws: POSIXError.self) { try child.writeLine("after exit") }
    }
    #endif

    private func temporaryHome() throws -> URL {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        return home
    }

    private func fixture(_ name: String) throws -> String {
        let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/agent-cli")
        return try String(contentsOf: fixtures.appendingPathComponent(name), encoding: .utf8)
    }
}
