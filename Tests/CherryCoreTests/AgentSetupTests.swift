import Foundation
import Synchronization
import Testing
@testable import CherryCore

private let packageAsset = "codex-package-aarch64-apple-darwin.tar.gz"
private let packageSums = "codex-package_SHA256SUMS"
private let packageSum = String(repeating: "a", count: 64)
private let homebrewCodex = "/opt/homebrew/bin/codex"
private let claudePath = "/invented/.local/bin/claude"
private let forbidden = ["npm", "brew", "sudo", "osascript", "Terminal"]

/// Serves an invented Codex release from memory: no network.
private struct FakeDownloader: ToolDownloader {
    func data(_ url: URL) async throws -> Data {
        let assets = [packageAsset, packageSums].map { ["name": $0, "browser_download_url": "https://example.invalid/\($0)"] }
        return try JSONSerialization.data(withJSONObject: ["tag_name": "rust-v0.180.0", "assets": assets])
    }

    func file(_ url: URL, to: URL) async throws {
        let body = url.lastPathComponent == packageSums ? "\(packageSum)  \(packageAsset)\n" : "archive bytes"
        try Data(body.utf8).write(to: to)
    }
}

/// Records every command and the environment it got. Answers the checks, the extraction, the CLIs and the install script;
/// file moves inside the temporary home run for real.
private final class FakeRunner: CommandRunner, Sendable {
    /// What `claude --version` prints until `claude update` runs.
    let claudeVersion: String
    let claudeUpdated: String
    let scriptStatus: Int32
    private let state = Mutex<(commands: [[String]], environments: [[String: String]], claudeUpdated: Bool)>(([], [], false))
    var commands: [[String]] { state.withLock { $0.commands } }
    var environments: [[String: String]] { state.withLock { $0.environments } }

    init(claudeVersion: String = "2.1.0 (Claude Code)", claudeUpdated: String = "2.1.400 (Claude Code)", scriptStatus: Int32 = 0) {
        self.claudeVersion = claudeVersion; self.claudeUpdated = claudeUpdated; self.scriptStatus = scriptStatus
    }

    func recordingEnvironment(_ environment: [String: String]) -> FakeRunner {
        state.withLock { $0.environments.append(environment) }
        return self
    }

    func run(_ args: [String], in dir: URL) -> CommandResult {
        state.withLock { $0.commands.append(args) }
        let ok = CommandResult(status: 0, out: "", err: "")
        switch args.first {
        case "/usr/bin/shasum": return CommandResult(status: 0, out: "\(packageSum)  \(args.last!)\n", err: "")
        case "/usr/bin/tar" where args[1] == "-tzf": return CommandResult(status: 0, out: "bin/\nbin/codex\n", err: "")
        case "/usr/bin/tar":
            let codex = URL(fileURLWithPath: args[args.count - 1]).appendingPathComponent("bin/codex")
            try? FileManager.default.createDirectory(at: codex.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? Data("new codex".utf8).write(to: codex)
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: codex.path)
            return ok
        case "/usr/bin/codesign", "/usr/bin/xattr": return ok
        case "/bin/bash": return CommandResult(status: scriptStatus, out: "", err: "")
        case homebrewCodex: return CommandResult(status: 0, out: "codex-cli 0.100.0\n", err: "")
        case claudePath where args.last == "update":
            state.withLock { $0.claudeUpdated = true }
            return ok
        case claudePath:
            let updated = state.withLock { $0.claudeUpdated }
            return CommandResult(status: 0, out: (updated ? claudeUpdated : claudeVersion) + "\n", err: "")
        default:
            if args.first?.hasSuffix("/codex") == true { return CommandResult(status: 0, out: "codex-cli 0.180.0\n", err: "") }
            return ProcessRunner().run(args, in: dir)
        }
    }
}

private func temporaryHome() throws -> URL {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent("agent-setup-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    return home
}

private func appCodex(_ home: URL) -> String { appToolsDirectory(home: home.path).appendingPathComponent("codex").path }

/// Looks in the real search order: files inside the temporary home on disk, and the invented paths in `elsewhere`.
/// Nothing installed on this Mac counts.
private func setup(_ home: URL, _ runner: FakeRunner, elsewhere: Set<String> = []) -> AgentSetup {
    AgentSetup(
        runner: { runner.recordingEnvironment($0) },
        downloader: FakeDownloader(),
        locate: { provider in
            locateAgentCLI(provider, home: home.path, path: "") { candidate in
                elsewhere.contains(candidate) || (candidate.hasPrefix(home.path + "/") && FileManager.default.isExecutableFile(atPath: candidate))
            }
        },
        home: home,
        arch: "arm64",
        environment: ["HOME": home.path, "PATH": "/usr/bin:/bin", "ANTHROPIC_API_KEY": "invented"]
    )
}

private final class Steps: Sendable {
    private let seen = Mutex<[AgentSetupStep]>([])
    var all: [AgentSetupStep] { seen.withLock { $0 } }
    func add(_ step: AgentSetupStep) { seen.withLock { $0.append(step) } }
}

@Suite struct AgentSetupTests {
    @Test("Codex sem npm nem Homebrew") func installsCodexWithoutNpmOrHomebrew() async throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let runner = FakeRunner()
        let steps = Steps()
        let result = await setup(home, runner).ensureReady(.codex) { steps.add($0) }
        #expect(result == .success(appCodex(home)))
        #expect(steps.all == [.installing])
        // installRelease ran: the archive was checked and the entry exposed in tools/bin.
        #expect(runner.commands.contains { $0.first == "/usr/bin/shasum" })
        #expect(try String(contentsOfFile: appCodex(home), encoding: .utf8) == "new codex")
    }

    @Test("Codex antigo do Homebrew") func installsAppCopyOverOldHomebrewCodex() async throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let runner = FakeRunner()
        let steps = Steps()
        let result = await setup(home, runner, elsewhere: [homebrewCodex]).ensureReady(.codex) { steps.add($0) }
        #expect(result == .success(appCodex(home)))
        #expect(steps.all == [.updating])
        #expect(runner.commands.contains([homebrewCodex, "--version"]))
        // The Homebrew copy is only asked its version: nothing updates or removes it.
        #expect(runner.commands.filter { $0.contains(homebrewCodex) } == [[homebrewCodex, "--version"]])
    }

    @Test("Codex do app já atual") func leavesCurrentCodexAlone() async throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let runner = FakeRunner()
        let steps = Steps()
        let result = await setup(home, runner, elsewhere: [homebrewCodex]).ensureReady(.codex) { steps.add($0) }
        #expect(result == .success(appCodex(home)))
        let again = FakeRunner()
        #expect(await setup(home, again, elsewhere: [homebrewCodex]).ensureReady(.codex) { steps.add($0) } == .success(appCodex(home)))
        #expect(again.commands == [[appCodex(home), "--version"]])
    }

    @Test("Claude antigo atualiza") func updatesOldClaude() async {
        let runner = FakeRunner()
        let steps = Steps()
        let result = await setup(URL(fileURLWithPath: "/invented"), runner, elsewhere: [claudePath]).ensureReady(.claudeAgent) { steps.add($0) }
        #expect(result == .success(claudePath))
        #expect(steps.all == [.updating])
        #expect(runner.commands.contains([claudePath, "update"]))
        #expect(!runner.commands.contains { $0.first == "/bin/bash" })
        // Runs with the provider's clean environment: no paid key.
        #expect(runner.environments.allSatisfy { $0["ANTHROPIC_API_KEY"] == nil && $0["CLAUDE_CODE_RETRY_WATCHDOG"] == "1" })
    }

    @Test("Claude que continua antigo roda o script de novo") func reinstallsClaudeWhenUpdateLeavesItOld() async {
        let runner = FakeRunner(claudeUpdated: "2.1.0 (Claude Code)")
        let result = await setup(URL(fileURLWithPath: "/invented"), runner, elsewhere: [claudePath]).ensureReady(.claudeAgent) { _ in }
        #expect(runner.commands.contains([claudePath, "update"]))
        #expect(runner.commands.contains { $0.first == "/bin/bash" && $0.last?.contains("https://claude.ai/install.sh") == true })
        // Still old after both: the person sees a failed install, never a CLI below the minimum.
        #expect(result == .failure(.installFailed))
    }

    @Test("sem rede na instalação", arguments: [Int32(6), 7, 28])
    func offlineInstall(status: Int32) async {
        let runner = FakeRunner(scriptStatus: status)
        let steps = Steps()
        let result = await setup(URL(fileURLWithPath: "/invented"), runner).ensureReady(.claudeAgent) { steps.add($0) }
        #expect(result == .failure(.offline))
        #expect(steps.all == [.installing])
    }

    @Test("outra falha do script") func otherScriptFailure() async {
        let result = await setup(URL(fileURLWithPath: "/invented"), FakeRunner(scriptStatus: 1)).ensureReady(.antigravity) { _ in }
        #expect(result == .failure(.installFailed))
    }

    @Test("nunca chama npm, brew ou Terminal") func neverCallsNpmBrewOrTerminal() async throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let runner = FakeRunner()
        _ = await setup(home, runner, elsewhere: [homebrewCodex]).ensureReady(.codex) { _ in }
        _ = await setup(home, runner, elsewhere: [claudePath]).ensureReady(.claudeAgent) { _ in }
        _ = await setup(home, runner).ensureReady(.antigravity) { _ in }
        let offline = FakeRunner(scriptStatus: 6)
        _ = await setup(home, offline).ensureReady(.claudeAgent) { _ in }
        #expect(!runner.commands.isEmpty && !offline.commands.isEmpty)
        for command in runner.commands + offline.commands {
            let words = command.joined(separator: " ").split { !$0.isLetter }.map(String.init)
            for word in forbidden { #expect(!words.contains(word), "\(command)") }
        }
        for provider in AgentProvider.allCases {
            let words = (agentInstallCommand(provider) ?? []).joined(separator: " ").split { !$0.isLetter }.map(String.init)
            #expect(forbidden.allSatisfy { !words.contains($0) })
        }
        let source = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Sources/CherryCore/AgentProviders.swift").standardizedFileURL, encoding: .utf8)
        #expect(source.range(of: #"npm", "install|"--cask"#, options: .regularExpression) == nil)
    }
}
