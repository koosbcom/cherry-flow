import Foundation
import Testing
@testable import CherryCore

private final class LogoutRunner: CommandRunner, @unchecked Sendable {
    var commands: [[String]] = []
    var status: Int32 = 0
    func run(_ args: [String], in dir: URL) -> CommandResult {
        commands.append(args)
        return CommandResult(status: status, out: "", err: "")
    }
}

private let secret = "sk-invented-0000"

@Suite struct ProviderConfigFixTests {
    private let home: URL

    init() throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("provider-config-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }

    private var claudeFile: URL { home.appendingPathComponent(".claude/settings.json") }
    private var codexAuth: URL { home.appendingPathComponent(".codex/auth.json") }
    private var codexConfig: URL { home.appendingPathComponent(".codex/config.toml") }
    private var agyFile: URL { home.appendingPathComponent(".gemini/antigravity-cli/settings.json") }

    private func put(_ text: String, at file: URL, mode: Int = 0o600) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: file.path)
    }

    private func json(_ file: URL) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
    }

    private func mode(_ path: URL) throws -> Int {
        try #require(try FileManager.default.attributesOfItem(atPath: path.path)[.posixPermissions] as? Int)
    }

    private func writeAll() throws {
        try put(#"{"apiKeyHelper":"/bin/echo \#(secret)","env":{"ANTHROPIC_API_KEY":"\#(secret)","KEEP":"x"},"theme":"dark"}"#, at: claudeFile)
        try put(#"{"OPENAI_API_KEY":"\#(secret)","tokens":{"id":"invented-id"}}"#, at: codexAuth)
        try put(#"{"modelProvider":"gemini","theme":"light"}"#, at: agyFile, mode: 0o644)
    }

    @Test("acha chave no Claude") func findsClaudeKey() throws {
        defer { try? FileManager.default.removeItem(at: home) }
        try writeAll()
        let issues = configIssues(.claudeAgent, home: home)
        #expect(issues == [
            .jsonKey(.claudeAgent, file: claudeFile, path: ["apiKeyHelper"]),
            .jsonKey(.claudeAgent, file: claudeFile, path: ["env", "ANTHROPIC_API_KEY"]),
        ])
        #expect(apiKeyRisks(provider: .claudeAgent, home: home.path).count == 2)
        #expect(configIssues(.claudeAgent, home: home, login: .apiKeyLogin).last == .loginUsesKey(.claudeAgent))
        #expect(configIssues(.claudeAgent, home: home, login: .connected).count == 2)
    }

    @Test("acha chave no Codex") func findsCodexKey() throws {
        defer { try? FileManager.default.removeItem(at: home) }
        try writeAll()
        #expect(configIssues(.codex, home: home) == [.jsonKey(.codex, file: codexAuth, path: ["OPENAI_API_KEY"])])

        try put(#"{"OPENAI_API_KEY":null}"#, at: codexAuth)
        try put("model = \"o3\"\nforced_login_method = \"api\"\n[profiles.a]\npreferred_auth_method = \"chatgpt\"\n", at: codexConfig)
        #expect(configIssues(.codex, home: home) == [.tomlLine(.codex, file: codexConfig, key: "forced_login_method")])
        try put("preferred_auth_method = \"apikey\" # paid\n", at: codexConfig)
        #expect(configIssues(.codex, home: home) == [.tomlLine(.codex, file: codexConfig, key: "preferred_auth_method")])
    }

    @Test("acha Gemini no Antigravity") func findsGemini() throws {
        defer { try? FileManager.default.removeItem(at: home) }
        try writeAll()
        #expect(configIssues(.antigravity, home: home) == [.jsonKey(.antigravity, file: agyFile, path: ["modelProvider"])])
        try put(#"{"modelProvider":"google"}"#, at: agyFile)
        #expect(configIssues(.antigravity, home: home).isEmpty)
    }

    @Test("cópia igual ao original") func backupMatches() throws {
        defer { try? FileManager.default.removeItem(at: home) }
        try writeAll()
        let original = try Data(contentsOf: claudeFile)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let folder = try backupAndFix(configIssues(.claudeAgent, home: home), home: home, now: now, runner: LogoutRunner())
        #expect(folder.deletingLastPathComponent().standardizedFileURL == providerConfigBackupRoot(.claudeAgent, home: home).standardizedFileURL)
        #expect(folder.path.contains("/Library/Application Support/Cherry Flow/backups/provider-config/claudeAgent/"))
        let copy = folder.appendingPathComponent("settings.json")
        #expect(try Data(contentsOf: copy) == original)
        #expect(try mode(folder) == 0o700)
        #expect(try mode(copy) == 0o600)

        // A second run in the same second keeps the first copy and adds a suffix.
        try writeAll()
        let again = try backupAndFix(configIssues(.claudeAgent, home: home), home: home, now: now, runner: LogoutRunner())
        #expect(again.lastPathComponent == folder.lastPathComponent + "-2")
        #expect(try Data(contentsOf: copy) == original)
    }

    @Test("corrige mantendo o resto") func fixKeepsTheRest() throws {
        defer { try? FileManager.default.removeItem(at: home) }
        try writeAll()
        try put("# top\nmodel = \"o3\"\n  forced_login_method = \"api\"\n\n[tools]\nweb = true\n", at: codexConfig, mode: 0o640)
        for provider in AgentProvider.allCases {
            try backupAndFix(configIssues(provider, home: home), home: home, runner: LogoutRunner())
            #expect(configIssues(provider, home: home).isEmpty)
        }
        let claude = try json(claudeFile)
        #expect(claude["apiKeyHelper"] == nil)
        #expect(claude["theme"] as? String == "dark")
        #expect(claude["env"] as? [String: String] == ["KEEP": "x"])
        let auth = try json(codexAuth)
        #expect(auth["OPENAI_API_KEY"] == nil)
        #expect(auth["tokens"] as? [String: String] == ["id": "invented-id"])
        #expect(try String(contentsOf: codexConfig, encoding: .utf8) == "# top\nmodel = \"o3\"\n\n[tools]\nweb = true\n")
        let agy = try json(agyFile)
        #expect(agy["modelProvider"] == nil)
        #expect(agy["theme"] as? String == "light")
        // Permissions stay as they were.
        #expect(try mode(claudeFile) == 0o600)
        #expect(try mode(codexConfig) == 0o640)
        #expect(try mode(agyFile) == 0o644)

        // An env left empty is dropped.
        try put(#"{"env":{"OPENAI_API_KEY":"\#(secret)"},"model":"opus"}"#, at: claudeFile)
        try backupAndFix(configIssues(.claudeAgent, home: home), home: home, runner: LogoutRunner())
        let onlyModel = try json(claudeFile)
        #expect(onlyModel.keys.sorted() == ["model"])

        // A key sign-in is fixed by the provider's sign-out.
        let runner = LogoutRunner()
        try backupAndFix([.loginUsesKey(.codex)], home: home, runner: runner)
        #expect(runner.commands.count == 1)
        #expect(runner.commands.first?.suffix(1) == ["logout"])
        let claudeRunner = LogoutRunner()
        try backupAndFix([.loginUsesKey(.claudeAgent)], home: home, runner: claudeRunner)
        #expect(claudeRunner.commands.first?.suffix(2) == ["auth", "logout"])
    }

    @Test("sem cópia não corrige") func noBackupNoFix() throws {
        defer { try? FileManager.default.removeItem(at: home) }
        try writeAll()
        let original = try Data(contentsOf: claudeFile)
        // A plain file where the backups folder should go makes the copy fail.
        try put("not a folder", at: home.appendingPathComponent("Library/Application Support/Cherry Flow/backups"))
        let runner = LogoutRunner()
        #expect(throws: ConfigFixError.self) {
            try backupAndFix(configIssues(.claudeAgent, home: home, login: .apiKeyLogin), home: home, runner: runner)
        }
        #expect(try Data(contentsOf: claudeFile) == original)
        #expect(runner.commands.isEmpty)
    }

    @Test("nunca mostra o valor") func neverShowsTheValue() throws {
        defer { try? FileManager.default.removeItem(at: home) }
        try writeAll()
        try put("forced_login_method = \"api\"\n", at: codexConfig)
        var seen: [String] = []
        let runner = LogoutRunner()
        runner.status = 1
        for provider in AgentProvider.allCases {
            let issues = configIssues(provider, home: home, login: .apiKeyLogin)
            seen += issues.map(\.summary) + [String(describing: issues), String(reflecting: issues)]
            seen += apiKeyRisks(provider: provider, home: home.path)
            do { try backupAndFix(issues, home: home, runner: runner) } catch { seen.append(String(describing: error)) }
        }
        let backups = home.appendingPathComponent("Library/Application Support/Cherry Flow/backups")
        try FileManager.default.removeItem(at: backups)
        try put("not a folder", at: backups)
        try writeAll()
        do { try backupAndFix(configIssues(.claudeAgent, home: home), home: home, runner: runner) } catch { seen.append(String(describing: error)) }
        seen += runner.commands.map { $0.joined(separator: " ") }
        #expect(seen.count > 10)
        #expect(!seen.contains { $0.contains(secret) })
    }

    @Test("frases leigas") func plainSentences() throws {
        let file = URL(fileURLWithPath: "/tmp/x.json")
        let issues: [ConfigIssue] = AgentProvider.allCases.flatMap { provider in
            [.jsonKey(provider, file: file, path: ["apiKeyHelper"]), .tomlLine(provider, file: file, key: "forced_login_method"), .loginUsesKey(provider)]
        }
        for language in ["en", "pt-BR"] {
            let hook = try catalogHook(language)
            let summaries = withCoreText(hook) { issues.map(\.summary) }
            for summary in summaries {
                for word in ["terminal", "api", "cli", "token", "apikeyhelper"] {
                    #expect(!summary.lowercased().contains(word), "\(language): \(summary)")
                }
            }
        }
        let pt = withCoreText(try catalogHook("pt-BR")) { ConfigIssue.jsonKey(.claudeAgent, file: file, path: ["apiKeyHelper"]).summary }
        #expect(pt == "O Claude Code está usando uma chave paga em vez da sua assinatura. O Cherry Flow pode corrigir isso e guarda uma cópia da configuração atual.")
    }
}
