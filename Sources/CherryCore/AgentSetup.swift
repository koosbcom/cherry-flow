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

    /// `runner` gets the environment each command runs with (`agentChildEnvironment` for the provider).
    /// `locate` must search the app's tools folder first (`locateAgentCLI` does), so a fresh copy wins over an old one.
    public init(
        runner: @escaping @Sendable ([String: String]) -> any CommandRunner = { ProcessRunner(environment: $0) },
        downloader: any ToolDownloader = URLSessionToolDownloader(),
        locate: @escaping @Sendable (AgentProvider) -> String? = { locateAgentCLI($0) },
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        arch: String = machineArchitecture(),
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        self.runner = runner
        self.downloader = downloader
        self.locate = locate
        self.home = home
        self.arch = arch
        self.environment = environment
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

        // Found again, so the copy in the app's tools folder wins over an old one elsewhere.
        guard let ready = locate(provider), await !needsUpdate(provider, cli: ready, runner: runner) else {
            return .failure(.installFailed)
        }
        return .success(ready)
    }

    private func install(_ provider: AgentProvider, runner: any CommandRunner) async -> Result<Void, OnboardingProblem> {
        switch toolSource(provider.managedTool).install {
        case .githubRelease:
            return await installRelease(provider.managedTool, arch: arch, home: home, downloader: downloader, runner: runner).map { _ in }
        case .officialScript:
            guard let command = agentInstallCommand(provider) else { return .failure(.installFailed) }
            let result = await run(command, runner: runner)
            guard result.status != 0 else { return .success(()) }
            return .failure(OnboardingProblem.problem(curlExit: result.status) == .offline ? .offline : .installFailed)
        case .appleCommandLineTools:
            return .failure(.installFailed)
        }
    }

    /// The vendor's update command first; when it fails or leaves the CLI old, the install again.
    /// A Codex outside the tools folder stays where it is: the app installs its own copy, which is found first.
    private func update(_ provider: AgentProvider, cli: String, runner: any CommandRunner) async -> Result<Void, OnboardingProblem> {
        if case let .command(arguments) = toolSource(provider.managedTool).update {
            let result = await run([cli] + arguments, runner: runner)
            if result.status == 0, let updated = locate(provider), await !needsUpdate(provider, cli: updated, runner: runner) {
                return .success(())
            }
        }
        return await install(provider, runner: runner)
    }

    private func needsUpdate(_ provider: AgentProvider, cli: String, runner: any CommandRunner) async -> Bool {
        guard provider.minimumVersion != nil else { return false }
        let version = await run([cli] + provider.versionArguments, runner: runner)
        return agentNeedsUpdate(provider, versionOutput: version.status == 0 ? version.out + "\n" + version.err : "")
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

/// The Mac's processor as `uname -m` names it: `arm64` or `x86_64`.
public func machineArchitecture() -> String {
    var info = utsname()
    uname(&info)
    return withUnsafeBytes(of: &info.machine) { bytes in
        String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
    }
}
