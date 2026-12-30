import Foundation

// CF-575: one click leaves Claude Code, Codex or Antigravity installed and at its minimum version.
// Never sudo, brew, npm or osascript, and never the Terminal: Codex comes from its release, the others from their own script.

/// What `AgentSetup` is doing, so the screen can say it.
public enum AgentSetupStep: Equatable, Sendable {
    case installing
    case updating
}

public struct AgentSetup: Sendable {
    private let runner: @Sendable ([String: String]) -> any CommandRunner
    private let downloader: any ToolDownloader
    private let locate: @Sendable (AgentProvider) -> String?
    private let home: URL
    private let arch: String
    private let environment: [String: String]
    /// Where the install script is downloaded before it runs.
    private let temporary: URL

    /// `runner` gets the environment each command runs with (`agentChildEnvironment` for the provider).
    /// `locate` must search the app's tools folder first (`locateAgentCLI` does), so a fresh copy wins over an old one.
    /// Without one, it searches `home` and the `PATH` in `environment`: the same home the install writes into.
    public init(
        runner: @escaping @Sendable ([String: String]) -> any CommandRunner = { ProcessRunner(environment: $0) },
        downloader: any ToolDownloader = URLSessionToolDownloader(),
        locate: (@Sendable (AgentProvider) -> String?)? = nil,
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        arch: String = machineArchitecture(),
        environment: [String: String] = ProcessInfo.processInfo.environment,
        temporary: URL = FileManager.default.temporaryDirectory
    ) {
        self.runner = runner
        self.downloader = downloader
        let searchHome = home.path, searchPath = environment["PATH"] ?? ""
        self.locate = locate ?? { locateAgentCLI($0, home: searchHome, path: searchPath) }
        self.home = home
        self.arch = arch
        self.environment = environment
        self.temporary = temporary
    }

    /// Installs the CLI when it is missing and updates it when it is too old. Returns the path of a CLI at the minimum version.
    public func ensureReady(
        _ provider: AgentProvider,
        progress: @Sendable (AgentSetupStep) async -> Void
    ) async -> Result<String, OnboardingProblem> {
        var base = environment
        base["HOME"] = home.path
        let runner = runner(agentChildEnvironment(base: base, provider: provider))

        if let found = locate(provider) {
            guard await needsUpdate(provider, cli: found, runner: runner) else { return .success(found) }
            await progress(.updating)
            if case let .failure(problem) = await update(provider, cli: found, runner: runner) { return .failure(problem) }
        } else {
            await progress(.installing)
            if case let .failure(problem) = await install(provider, runner: runner) { return .failure(problem) }
        }

        // Found again, so the copy in the app's tools folder wins over an old one elsewhere. It must also run.
        guard let ready = locate(provider), await runs(provider, cli: ready, runner: runner) else {
            return .failure(.installFailed)
        }
        return .success(ready)
    }

    private func install(_ provider: AgentProvider, runner: any CommandRunner) async -> Result<Void, OnboardingProblem> {
        switch toolSource(provider.managedTool).install {
        case .githubRelease:
            return await installRelease(provider.managedTool, arch: arch, home: home, downloader: downloader, runner: runner).map { _ in }
        case let .officialScript(script):
            return await runScript(script, runner: runner)
        case .appleCommandLineTools:
            return .failure(.installFailed)
        }
    }

    /// Downloads the script, then runs it, as two commands: only curl's own status can mean the Mac is offline.
    private func runScript(_ script: URL, runner: any CommandRunner) async -> Result<Void, OnboardingProblem> {
        var template = temporary.appendingPathComponent("cherry-install-XXXXXX").path.utf8CString
        let made = template.withUnsafeMutableBufferPointer { buffer in buffer.baseAddress.flatMap { mkdtemp($0) } != nil }
        guard made else { return .failure(.installFailed) }
        let folder = template.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let file = (folder as NSString).appendingPathComponent("install.sh")
        let download = await run(agentScriptDownload(script, to: file), runner: runner)
        guard download.status == 0 else {
            return .failure(OnboardingProblem.problem(curlExit: download.status) == .offline ? .offline : .installFailed)
        }
        let installed = await run(["/bin/bash", file], runner: runner)
        return installed.status == 0 ? .success(()) : .failure(.installFailed)
    }

    /// The vendor's update command first, but only for a copy its own installer put there: an npm or Homebrew copy
    /// would hand the update to that package manager. When it fails or leaves the CLI old, the install runs again.
    /// A Codex outside the tools folder stays where it is: the app installs its own copy, which is found first.
    private func update(_ provider: AgentProvider, cli: String, runner: any CommandRunner) async -> Result<Void, OnboardingProblem> {
        if case let .command(arguments) = toolSource(provider.managedTool).update, isNativeInstall(provider, cli: cli) {
            let result = await run([cli] + arguments, runner: runner)
            if result.status == 0, let updated = locate(provider), await runs(provider, cli: updated, runner: runner) {
                return .success(())
            }
        }
        return await install(provider, runner: runner)
    }

    /// True only for the launcher the official script installs: `~/.local/bin/claude`, a link whose real path is a
    /// plain file directly inside the real `~/.local/share/claude/versions` folder (not a link, not deeper, so an npm
    /// prefix placed under `versions` never counts). Anything else gets the official installer, never `claude update`.
    func isNativeInstall(_ provider: AgentProvider, cli: String) -> Bool {
        guard provider == .claudeAgent, let home = canonicalPath(home.path) else { return false }
        let launchers = [home, self.home.path].map { ($0 as NSString).appendingPathComponent(".local/bin/claude") }
        guard launchers.contains(cli), let binary = canonicalPath(cli) else { return false }
        let versions = (home as NSString).appendingPathComponent(".local/share/claude/versions")
        var info = stat()
        guard lstat(versions, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, canonicalPath(versions) == versions else { return false }
        guard (binary as NSString).deletingLastPathComponent == versions else { return false }
        return lstat(binary, &info) == 0 && info.st_mode & S_IFMT == S_IFREG
    }

    private func needsUpdate(_ provider: AgentProvider, cli: String, runner: any CommandRunner) async -> Bool {
        guard provider.minimumVersion != nil else { return false }
        return agentNeedsUpdate(provider, versionOutput: await versionOutput(provider, cli: cli, runner: runner) ?? "")
    }

    /// The CLI answers `--version`, and at the minimum version when the provider has one.
    private func runs(_ provider: AgentProvider, cli: String, runner: any CommandRunner) async -> Bool {
        guard let output = await versionOutput(provider, cli: cli, runner: runner) else { return false }
        return !agentNeedsUpdate(provider, versionOutput: output)
    }

    /// What the CLI's version command printed, both streams; nil when it failed.
    private func versionOutput(_ provider: AgentProvider, cli: String, runner: any CommandRunner) async -> String? {
        let version = await run([cli] + provider.versionArguments, runner: runner)
        return version.status == 0 ? version.out + "\n" + version.err : nil
    }

    private func run(_ arguments: [String], runner: any CommandRunner) async -> CommandResult {
        let home = home
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: runner.run(arguments, in: home))
            }
        }
    }
}

/// `realpath(3)`: the absolute path with every link followed. Nil when the path does not exist.
func canonicalPath(_ path: String) -> String? {
    guard let resolved = realpath(path, nil) else { return nil }
    defer { free(resolved) }
    return String(cString: resolved)
}

/// The Mac's processor as `uname -m` names it: `arm64` or `x86_64`.
public func machineArchitecture() -> String {
    var info = utsname()
    uname(&info)
    return withUnsafeBytes(of: &info.machine) { bytes in
        String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
    }
}
