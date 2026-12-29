import Foundation
import Synchronization
import Testing
@testable import CherryCore

private let packageAsset = "codex-package-aarch64-apple-darwin.tar.gz"
private let packageSums = "codex-package_SHA256SUMS"
private let packageSum = String(repeating: "a", count: 64)
private let homebrewCodex = "/opt/homebrew/bin/codex"
private let claudePath = "/invented/.local/bin/claude"
private let npmClaude = "/opt/homebrew/bin/claude"
private let agyPath = "/invented/.local/bin/agy"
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
    let curlStatus: Int32
    let agyWorks: Bool
    private let state = Mutex<(commands: [[String]], environments: [[String: String]], claudeUpdated: Bool, scriptRan: Bool)>(([], [], false, false))
    /// True once the install script ran and exited 0.
    var scriptRan: Bool { state.withLock { $0.scriptRan } }
    var commands: [[String]] { state.withLock { $0.commands } }
    var environments: [[String: String]] { state.withLock { $0.environments } }

    init(
        claudeVersion: String = "2.1.0 (Claude Code)", claudeUpdated: String = "2.1.400 (Claude Code)",
        curlStatus: Int32 = 0, scriptStatus: Int32 = 0, agyWorks: Bool = true
    ) {
        self.claudeVersion = claudeVersion; self.claudeUpdated = claudeUpdated
        self.curlStatus = curlStatus; self.scriptStatus = scriptStatus; self.agyWorks = agyWorks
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
        case "/usr/bin/curl": return CommandResult(status: curlStatus, out: "", err: "")
        case "/bin/bash":
            // The script installs the native Claude at its current version.
            if scriptStatus == 0 { state.withLock { $0.scriptRan = true; $0.claudeUpdated = true } }
            return CommandResult(status: scriptStatus, out: "", err: "")
        case npmClaude: return CommandResult(status: 0, out: claudeVersion + "\n", err: "")
        case agyPath: return CommandResult(status: agyWorks ? 0 : 1, out: agyWorks ? "1.0.0\n" : "", err: "")
        case homebrewCodex: return CommandResult(status: 0, out: "codex-cli 0.100.0\n", err: "")
        case let first? where first.hasSuffix("/.local/bin/claude") && args.last == "update":
            state.withLock { $0.claudeUpdated = true }
            return ok
        case let first? where first.hasSuffix("/.local/bin/claude"):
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
/// `afterScript` paths exist only once the install script ran.
private func setup(_ home: URL, _ runner: FakeRunner, elsewhere: Set<String> = [], afterScript: Set<String> = []) -> AgentSetup {
    AgentSetup(
        runner: { runner.recordingEnvironment($0) },
        downloader: FakeDownloader(),
        locate: { provider in
            locateAgentCLI(provider, home: home.path, path: "") { candidate in
                elsewhere.contains(candidate) || (runner.scriptRan && afterScript.contains(candidate))
                    || (candidate.hasPrefix(home.path + "/") && FileManager.default.isExecutableFile(atPath: candidate))
            }
        },
        home: home,
        arch: "arm64",
        environment: ["HOME": home.path, "PATH": "/usr/bin:/bin", "ANTHROPIC_API_KEY": "invented"]
    )
}

/// A temporary home laid out as the official script leaves it: `~/.local/bin/claude` linked into a real
/// `~/.local/share/claude/versions` folder. With `versionsIn`, that folder is a link to `versionsIn` instead.
private func claudeHome(versionsIn package: String? = nil) throws -> (home: URL, claude: String) {
    let files = FileManager.default
    let home = try temporaryHome()
    let versions = home.appendingPathComponent(".local/share/claude/versions")
    try files.createDirectory(at: versions.deletingLastPathComponent(), withIntermediateDirectories: true)
    if let package {
        let target = home.appendingPathComponent(package)
        try files.createDirectory(at: target, withIntermediateDirectories: true)
        try files.createSymbolicLink(at: versions, withDestinationURL: target)
    } else {
        try files.createDirectory(at: versions, withIntermediateDirectories: true)
    }
    let binary = versions.appendingPathComponent("2.1.0")
    try Data("#!/bin/sh\n".utf8).write(to: binary)
    try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
    let claude = home.appendingPathComponent(".local/bin/claude")
    try files.createDirectory(at: claude.deletingLastPathComponent(), withIntermediateDirectories: true)
    try files.createSymbolicLink(at: claude, withDestinationURL: binary)
    return (home, claude.path)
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

    @Test("Claude antigo atualiza") func updatesOldClaude() async throws {
        let (home, claude) = try claudeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let runner = FakeRunner()
        let steps = Steps()
        let result = await setup(home, runner).ensureReady(.claudeAgent) { steps.add($0) }
        #expect(result == .success(claude))
        #expect(steps.all == [.updating])
        #expect(runner.commands.contains([claude, "update"]))
        #expect(!runner.commands.contains { $0.first == "/bin/bash" })
        // Runs with the provider's clean environment: no paid key.
        #expect(runner.environments.allSatisfy { $0["ANTHROPIC_API_KEY"] == nil && $0["CLAUDE_CODE_RETRY_WATCHDOG"] == "1" })
    }

    @Test("Claude que continua antigo roda o script de novo") func reinstallsClaudeWhenUpdateLeavesItOld() async throws {
        let (home, claude) = try claudeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let runner = FakeRunner(claudeUpdated: "2.1.0 (Claude Code)")
        let result = await setup(home, runner).ensureReady(.claudeAgent) { _ in }
        #expect(runner.commands.contains([claude, "update"]))
        #expect(runner.commands.contains { $0.first == "/usr/bin/curl" && $0.last == "https://claude.ai/install.sh" })
        #expect(runner.commands.contains { $0.first == "/bin/bash" })
        // Still old after both: the person sees a failed install, never a CLI below the minimum.
        #expect(result == .failure(.installFailed))
    }

    @Test("Claude do npm dentro de versions recebe o instalador oficial") func npmPrefixInsideVersionsGetsTheInstaller() async throws {
        let (home, claude) = try claudeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let files = FileManager.default
        // An npm prefix set to the versions folder: the launcher resolves to versions/lib/node_modules/…/cli.js.
        let versions = home.appendingPathComponent(".local/share/claude/versions")
        let package = versions.appendingPathComponent("lib/node_modules/@anthropic-ai/claude-code/cli.js")
        try files.createDirectory(at: package.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\n".utf8).write(to: package)
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: package.path)
        try files.removeItem(atPath: claude)
        try files.createSymbolicLink(atPath: claude, withDestinationPath: package.path)
        let runner = FakeRunner()
        let setup = setup(home, runner)
        #expect(!setup.isNativeInstall(.claudeAgent, cli: claude))
        #expect(await setup.ensureReady(.claudeAgent) { _ in } == .success(claude))
        #expect(runner.commands.contains { $0.first == "/usr/bin/curl" && $0.last == "https://claude.ai/install.sh" })
        #expect(!runner.commands.contains { $0.last == "update" })
    }

    @Test("Claude com versions ligado ao npm recebe o instalador oficial") func npmLinkedVersionsGetsTheInstaller() async throws {
        let (home, claude) = try claudeHome(versionsIn: "lib/node_modules/@anthropic-ai/claude-code")
        defer { try? FileManager.default.removeItem(at: home) }
        let runner = FakeRunner()
        let steps = Steps()
        let result = await setup(home, runner).ensureReady(.claudeAgent) { steps.add($0) }
        #expect(result == .success(claude))
        #expect(steps.all == [.updating])
        #expect(runner.commands.contains { $0.first == "/usr/bin/curl" && $0.last == "https://claude.ai/install.sh" })
        #expect(runner.commands.contains { $0.first == "/bin/bash" })
        for command in runner.commands {
            #expect(command.last != "update", "\(command)")
            #expect(!command.joined(separator: " ").split { !$0.isLetter }.contains("npm"), "\(command)")
        }
    }

    @Test("sem rede na instalação", arguments: [Int32(6), 7, 28])
    func offlineInstall(status: Int32) async {
        let runner = FakeRunner(curlStatus: status)
        let steps = Steps()
        let result = await setup(URL(fileURLWithPath: "/invented"), runner).ensureReady(.claudeAgent) { steps.add($0) }
        #expect(result == .failure(.offline))
        #expect(steps.all == [.installing])
        // A download that failed is never run.
        #expect(!runner.commands.contains { $0.first == "/bin/bash" })
    }

    @Test("curl 0, script exits 7 → .installFailed") func scriptSevenIsAFailedInstall() async {
        let runner = FakeRunner(curlStatus: 0, scriptStatus: 7)
        let result = await setup(URL(fileURLWithPath: "/invented"), runner).ensureReady(.claudeAgent) { _ in }
        #expect(result == .failure(.installFailed))
        #expect(runner.commands.contains { $0.first == "/usr/bin/curl" })
        #expect(runner.commands.contains { $0.first == "/bin/bash" })
    }

    @Test("curl 28 → .offline") func curlTimeoutIsOffline() async {
        let runner = FakeRunner(curlStatus: 28, scriptStatus: 2)
        #expect(await setup(URL(fileURLWithPath: "/invented"), runner).ensureReady(.claudeAgent) { _ in } == .failure(.offline))
        #expect(!runner.commands.contains { $0.first == "/bin/bash" })
        // Any other curl failure is a failed install.
        #expect(await setup(URL(fileURLWithPath: "/invented"), FakeRunner(curlStatus: 22)).ensureReady(.claudeAgent) { _ in } == .failure(.installFailed))
    }

    @Test("outra falha do script") func otherScriptFailure() async {
        let result = await setup(URL(fileURLWithPath: "/invented"), FakeRunner(scriptStatus: 1)).ensureReady(.antigravity) { _ in }
        #expect(result == .failure(.installFailed))
    }

    @Test("Claude do npm não roda claude update") func npmClaudeGetsTheOfficialInstaller() async {
        let runner = FakeRunner()
        let steps = Steps()
        let result = await setup(URL(fileURLWithPath: "/invented"), runner, elsewhere: [npmClaude], afterScript: [claudePath])
            .ensureReady(.claudeAgent) { steps.add($0) }
        #expect(result == .success(claudePath))
        #expect(steps.all == [.updating])
        #expect(!runner.commands.contains { $0.first == npmClaude && $0.last == "update" })
        #expect(runner.commands.contains { $0.first == "/usr/bin/curl" && $0.last == "https://claude.ai/install.sh" })
    }

    @Test("só o lançador nativo do Claude roda claude update") func onlyTheNativeClaudeLauncherIsNative() throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let files = FileManager.default
        let package = home.appendingPathComponent(".npm-global/lib/node_modules/@anthropic-ai/claude-code/cli.js")
        let native = home.appendingPathComponent(".local/share/claude/versions/2.1.400")
        let elsewhere = home.appendingPathComponent("tools/claude")
        let link = home.appendingPathComponent(".local/bin/claude")
        for file in [package, native, elsewhere] {
            try files.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("#!/bin/sh\n".utf8).write(to: file)
        }
        try files.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        let setup = AgentSetup(runner: { _ in FakeRunner() }, downloader: FakeDownloader(), home: home, environment: ["PATH": ""])
        // A link into the versions folder is the native launcher.
        try files.createSymbolicLink(at: link, withDestinationURL: native)
        #expect(setup.isNativeInstall(.claudeAgent, cli: link.path))
        #expect(!setup.isNativeInstall(.antigravity, cli: link.path))
        // A link into npm's packages, or anywhere else, is not.
        for target in [package, elsewhere] {
            try files.removeItem(at: link)
            try files.createSymbolicLink(at: link, withDestinationURL: target)
            #expect(!setup.isNativeInstall(.claudeAgent, cli: link.path))
        }
        // A plain wrapper script at the launcher's path is not verified, so it never gets `claude update`.
        try files.removeItem(at: link)
        try Data("#!/bin/sh\nexec npx @anthropic-ai/claude-code \"$@\"\n".utf8).write(to: link)
        #expect(!setup.isNativeInstall(.claudeAgent, cli: link.path))
        #expect(!setup.isNativeInstall(.claudeAgent, cli: npmClaude))
    }

    @Test("wrapper em ~/.local/bin/claude recebe o instalador oficial") func claudeWrapperGetsTheInstaller() async {
        let runner = FakeRunner()
        let wrapper = AgentSetup(
            runner: { runner.recordingEnvironment($0) }, downloader: FakeDownloader(),
            locate: { _ in claudePath }, home: URL(fileURLWithPath: "/invented"), arch: "arm64",
            environment: ["PATH": ""]
        )
        #expect(await wrapper.ensureReady(.claudeAgent) { _ in } == .success(claudePath))
        #expect(!runner.commands.contains([claudePath, "update"]))
        #expect(runner.commands.contains { $0.first == "/usr/bin/curl" && $0.last == "https://claude.ai/install.sh" })
    }

    @Test("Antigravity instalado precisa responder --version", arguments: [true, false])
    func antigravityMustRunAfterInstall(works: Bool) async {
        let runner = FakeRunner(agyWorks: works)
        let result = await setup(URL(fileURLWithPath: "/invented"), runner, afterScript: [agyPath]).ensureReady(.antigravity) { _ in }
        #expect(result == (works ? .success(agyPath) : .failure(.installFailed)))
        #expect(runner.commands.contains([agyPath, "--version"]))
    }

    @Test("a busca padrão usa o home e o PATH injetados") func defaultLocatorUsesInjectedHome() async throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let codex = home.appendingPathComponent(".local/bin/codex")
        try FileManager.default.createDirectory(at: codex.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\n".utf8).write(to: codex)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: codex.path)
        let runner = FakeRunner()
        let setup = AgentSetup(runner: { runner.recordingEnvironment($0) }, downloader: FakeDownloader(), home: home, arch: "arm64", environment: ["PATH": ""])
        #expect(await setup.ensureReady(.codex) { _ in } == .success(codex.path))
        #expect(runner.commands == [[codex.path, "--version"]])
    }

    @Test("nunca chama npm, brew ou Terminal") func neverCallsNpmBrewOrTerminal() async throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let runner = FakeRunner()
        _ = await setup(home, runner, elsewhere: [homebrewCodex]).ensureReady(.codex) { _ in }
        _ = await setup(home, runner, elsewhere: [claudePath]).ensureReady(.claudeAgent) { _ in }
        _ = await setup(home, runner).ensureReady(.antigravity) { _ in }
        let offline = FakeRunner(curlStatus: 6)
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
