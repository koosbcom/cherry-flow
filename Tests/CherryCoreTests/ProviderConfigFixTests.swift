import Foundation
import Testing
@testable import CherryCore

private final class LogoutRunner: CommandRunner, @unchecked Sendable {
    var commands: [[String]] = []
    var status: Int32 = 0
    var output = ""
    var onRun: () -> Void = {}
    func run(_ args: [String], in dir: URL) -> CommandResult {
        commands.append(args)
        onRun()
        return CommandResult(status: status, out: output, err: output)
    }
}

private let secret = "sk-invented-0000"

/// Everything written to this process's stdout and stderr while `body` runs.
private func capturedOutput(_ body: () -> Void) throws -> String {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("provider-config-log-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: file) }
    let fd = open(file.path, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
    try #require(fd >= 0)
    fflush(stdout); fflush(stderr)
    let savedOut = dup(1), savedErr = dup(2)
    dup2(fd, 1); dup2(fd, 2); close(fd)
    body()
    fflush(stdout); fflush(stderr)
    dup2(savedOut, 1); dup2(savedErr, 2); close(savedOut); close(savedErr)
    return try String(contentsOf: file, encoding: .utf8)
}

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
        let folder = try backupAndFix([.loginUsesKey(.claudeAgent)], home: home, runner: claudeRunner)
        #expect(claudeRunner.commands.first?.suffix(2) == ["auth", "logout"])
        // Nothing to copy: the run still gets its own dated 0700 folder.
        #expect(folder.deletingLastPathComponent().standardizedFileURL == providerConfigBackupRoot(.claudeAgent, home: home).standardizedFileURL)
        #expect(try mode(folder) == 0o700)
    }

    @Test("F9 sem pasta datada não há logout") func noFolderNoSignOut() throws {
        defer { try? FileManager.default.removeItem(at: home) }
        try put("not a folder", at: home.appendingPathComponent("Library/Application Support/Cherry Flow/backups"))
        let runner = LogoutRunner()
        #expect(throws: ConfigFixError.self) { try backupAndFix([.loginUsesKey(.claudeAgent)], home: home, runner: runner) }
        #expect(runner.commands.isEmpty)
    }

    @Test("F1 o logout do Codex só roda depois da cópia do auth.json") func codexLogoutKeepsACopy() throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let original = #"{"OPENAI_API_KEY":null,"tokens":{"id":"invented-id"}}"#
        try put(original, at: codexAuth)
        let runner = LogoutRunner()
        let auth = codexAuth
        runner.onRun = { try? FileManager.default.removeItem(at: auth) } // what `codex logout` does
        let folder = try backupAndFix(configIssues(.codex, home: home, login: .apiKeyLogin), home: home, runner: runner)
        #expect(runner.commands.count == 1)
        #expect(try String(contentsOf: folder.appendingPathComponent("auth.json"), encoding: .utf8) == original)
        #expect(try mode(folder.appendingPathComponent("auth.json")) == 0o600)

        // No copy, no sign-out.
        try put(original, at: codexAuth)
        let backups = home.appendingPathComponent("Library/Application Support/Cherry Flow/backups")
        try FileManager.default.removeItem(at: backups)
        try put("not a folder", at: backups)
        let blocked = LogoutRunner()
        #expect(throws: ConfigFixError.self) { try backupAndFix([.loginUsesKey(.codex)], home: home, runner: blocked) }
        #expect(blocked.commands.isEmpty)
        #expect(try String(contentsOf: codexAuth, encoding: .utf8) == original)
    }

    @Test("F1 chave no auth.json e login por chave: cópia, correção e logout por último") func codexKeyAndKeyLogin() throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let original = #"{"OPENAI_API_KEY":"\#(secret)","tokens":{"id":"invented-id"}}"#
        try put(original, at: codexAuth)
        try put("# top\nmodel = \"o3\"\nforced_login_method = \"api\"\n[tools]\nweb = true\n", at: codexConfig)
        let issues = configIssues(.codex, home: home, login: .apiKeyLogin)
        #expect(issues == [
            .jsonKey(.codex, file: codexAuth, path: ["OPENAI_API_KEY"]),
            .tomlLine(.codex, file: codexConfig, key: "forced_login_method"),
            .loginUsesKey(.codex),
        ])
        let runner = LogoutRunner()
        let auth = codexAuth, config = codexConfig
        var configAtLogout: String?
        runner.onRun = { // what `codex logout` does, after the settings were fixed
            configAtLogout = try? String(contentsOf: config, encoding: .utf8)
            try? FileManager.default.removeItem(at: auth)
        }
        let folder = try backupAndFix(issues, home: home, runner: runner)
        #expect(runner.commands.count == 1)
        #expect(runner.commands.first?.suffix(1) == ["logout"])
        let copy = folder.appendingPathComponent("auth.json")
        #expect(try Data(contentsOf: copy) == Data(original.utf8))
        #expect(try mode(folder) == 0o700)
        #expect(try mode(copy) == 0o600)
        let fixedConfig = "# top\nmodel = \"o3\"\n[tools]\nweb = true\n"
        #expect(configAtLogout == fixedConfig)
        #expect(try String(contentsOf: codexConfig, encoding: .utf8) == fixedConfig)

        // The copy fails (folder not writable): nothing is rewritten and logout never runs.
        try put(original, at: codexAuth)
        let tomlBefore = "forced_login_method = \"api\"\nmodel = \"o3\"\n"
        try put(tomlBefore, at: codexConfig)
        let root = providerConfigBackupRoot(.codex, home: home)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: root.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path) }
        let blocked = LogoutRunner()
        blocked.onRun = { try? FileManager.default.removeItem(at: auth) }
        #expect(throws: ConfigFixError.self) {
            try backupAndFix(configIssues(.codex, home: home, login: .apiKeyLogin), home: home, now: Date(timeIntervalSince1970: 1_900_000_000), runner: blocked)
        }
        #expect(blocked.commands.isEmpty)
        #expect(try String(contentsOf: codexAuth, encoding: .utf8) == original)
        #expect(try String(contentsOf: codexConfig, encoding: .utf8) == tomlBefore)
    }

    @Test("F2 config.toml com CRLF") func crlfConfig() throws {
        defer { try? FileManager.default.removeItem(at: home) }
        try put("model = \"o3\"\r\nforced_login_method = \"api\"\r\nweb = true\r\n", at: codexConfig)
        #expect(configIssues(.codex, home: home) == [.tomlLine(.codex, file: codexConfig, key: "forced_login_method")])
        try backupAndFix(configIssues(.codex, home: home), home: home, runner: LogoutRunner())
        #expect(try Data(contentsOf: codexConfig) == Data("model = \"o3\"\r\nweb = true\r\n".utf8))
    }

    @Test("F3 linha dentro de string multilinha fica") func multilineString() throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let basic = String(repeating: "\"", count: 3), literal = String(repeating: "'", count: 3)
        let text = "notes = \(basic)\nforced_login_method = \"api\"\n\(basic)\nlit = \(literal)\npreferred_auth_method = \"apikey\"\n\(literal)\n"
        try put(text, at: codexConfig)
        #expect(configIssues(.codex, home: home).isEmpty)
        try put(text + "forced_login_method = \"api\"\n", at: codexConfig)
        #expect(configIssues(.codex, home: home).count == 1)
        try backupAndFix(configIssues(.codex, home: home), home: home, runner: LogoutRunner())
        #expect(try String(contentsOf: codexConfig, encoding: .utf8) == text)
    }

    @Test("F3 acento combinante logo após as aspas não esconde a string") func combiningMarkAfterDelimiter() throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let basic = String(repeating: "\"", count: 3)
        // U+0301 right after the opening quotes joins them into one Character, but the string still opens there.
        let text = "notes = \(basic)\u{0301}\nforced_login_method = \"api\"\n\(basic)\n"
        try put(text, at: codexConfig)
        #expect(configIssues(.codex, home: home).isEmpty)
        try put(text + "forced_login_method = \"api\"\n", at: codexConfig)
        try backupAndFix(configIssues(.codex, home: home), home: home, runner: LogoutRunner())
        #expect(try Data(contentsOf: codexConfig) == Data(text.utf8))
    }

    @Test("F4 valor mudado depois da detecção fica") func revalidates() throws {
        defer { try? FileManager.default.removeItem(at: home) }
        try writeAll()
        let issues = configIssues(.antigravity, home: home)
        #expect(issues.count == 1)
        let changed = #"{"modelProvider":"google","theme":"light"}"#
        try put(changed, at: agyFile)
        try backupAndFix(issues, home: home, runner: LogoutRunner())
        #expect(try String(contentsOf: agyFile, encoding: .utf8) == changed)
    }

    @Test("F5 link simbólico continua link") func keepsSymlink() throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let real = home.appendingPathComponent("dotfiles/agy.json")
        try put(#"{"modelProvider":"gemini","theme":"light"}"#, at: real, mode: 0o640)
        try FileManager.default.createDirectory(at: agyFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: agyFile, withDestinationURL: real)
        try backupAndFix(configIssues(.antigravity, home: home), home: home, runner: LogoutRunner())
        let type = try FileManager.default.attributesOfItem(atPath: agyFile.path)[.type] as? FileAttributeType
        #expect(type == .typeSymbolicLink)
        #expect(try json(real)["modelProvider"] == nil)
        #expect(try json(real)["theme"] as? String == "light")
        #expect(try mode(real) == 0o640)
        #expect(configIssues(.antigravity, home: home).isEmpty)
    }

    @Test("F6 Claude conta chave presente mesmo nula") func claudeNullKeys() throws {
        defer { try? FileManager.default.removeItem(at: home) }
        try put(#"{"apiKeyHelper":null,"env":{"ANTHROPIC_API_KEY":null},"model":"opus"}"#, at: claudeFile)
        #expect(configIssues(.claudeAgent, home: home) == [
            .jsonKey(.claudeAgent, file: claudeFile, path: ["apiKeyHelper"]),
            .jsonKey(.claudeAgent, file: claudeFile, path: ["env", "ANTHROPIC_API_KEY"]),
        ])
        try backupAndFix(configIssues(.claudeAgent, home: home), home: home, runner: LogoutRunner())
        #expect(try json(claudeFile).keys.sorted() == ["model"])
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
        // The provider's own output carries the value; it must not reach any message or log.
        let runner = LogoutRunner()
        runner.status = 1
        runner.output = "Logged in using an API key - \(secret)"
        let home = home
        var failures: [String] = []
        let log = try capturedOutput {
            for provider in AgentProvider.allCases {
                let issues = configIssues(provider, home: home, login: .apiKeyLogin)
                seen += issues.map(\.summary) + [String(describing: issues), String(reflecting: issues)]
                seen += apiKeyRisks(provider: provider, home: home.path)
                do { try backupAndFix(issues, home: home, runner: runner) } catch { failures.append(String(describing: error)) }
            }
            do { try backupAndFix([.loginUsesKey(.codex)], home: home, runner: runner) } catch { failures.append(String(describing: error)) }
        }
        let backups = home.appendingPathComponent("Library/Application Support/Cherry Flow/backups")
        try FileManager.default.removeItem(at: backups)
        try put("not a folder", at: backups)
        try writeAll()
        let log2 = try capturedOutput {
            do { try backupAndFix(configIssues(.claudeAgent, home: home), home: home, runner: runner) } catch { failures.append(String(describing: error)) }
        }
        #expect(failures.count >= 3) // two sign-outs that fail and one copy that fails
        seen += failures + [log, log2]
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
