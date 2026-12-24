import Foundation
import Synchronization

public enum OnboardingState: Equatable, Sendable {
    case needsConsent
    case notFound
    case installing
    case needsLogin
    case loggingIn
    case connected
    case tooOld
    case apiKeyOnly
    case failed(String)
}

public func onboardingNeeded(connected: [AgentProvider]) -> Bool { connected.isEmpty }

public func finishOnboarding(settings: inout AppSettings, connected: [AgentProvider]) {
    guard !onboardingNeeded(connected: connected) else { return }
    let providers = AgentProvider.allCases.filter(connected.contains)
    applyAutoModels(&settings, connected: providers.map(\.rawValue))
}

public struct Onboarding: Sendable {
    private let runner: @Sendable (AgentProvider) -> any CommandRunner
    private let locate: @Sendable (AgentProvider) -> String?
    private let installCommand: @Sendable (AgentProvider) -> [String]?
    private let risks: @Sendable (AgentProvider) -> [String]
    private let pause: @Sendable (Duration) async -> Void
    private let home: URL

    public init(
        runner: any CommandRunner,
        locate: @escaping @Sendable (AgentProvider) -> String? = { locateAgentCLI($0) },
        installCommand: @escaping @Sendable (AgentProvider) -> [String]? = { agentInstallCommand($0) },
        risks: @escaping @Sendable (AgentProvider) -> [String] = { apiKeyRisks(provider: $0) },
        home: URL = defaultHome,
        pause: @escaping @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    ) {
        self.init(runner: { _ in runner }, locate: locate, installCommand: installCommand, risks: risks, home: home, pause: pause)
    }

    init(
        runner: @escaping @Sendable (AgentProvider) -> any CommandRunner,
        locate: @escaping @Sendable (AgentProvider) -> String? = { locateAgentCLI($0) },
        installCommand: @escaping @Sendable (AgentProvider) -> [String]? = { agentInstallCommand($0) },
        risks: @escaping @Sendable (AgentProvider) -> [String] = { apiKeyRisks(provider: $0) },
        home: URL = defaultHome,
        pause: @escaping @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    ) {
        self.runner = runner
        self.locate = locate
        self.installCommand = installCommand
        self.risks = risks
        self.pause = pause
        self.home = home
    }

    public func inspect(_ provider: AgentProvider, allowsAntigravity: Bool = false) -> OnboardingState {
        guard provider != .antigravity || allowsAntigravity else { return .needsConsent }
        guard let cli = locate(provider) else { return .notFound }
        return inspect(provider, cli: cli, runner: runner(provider))
    }

    private func inspect(_ provider: AgentProvider, cli: String, runner: any CommandRunner) -> OnboardingState {
        if provider.minimumVersion != nil {
            let version = runner.run([cli] + provider.versionArguments, in: home)
            guard version.status == 0 else {
                return .failed(coreText("Could not check the CLI version. Open Terminal to check the installation, then retry.", table: "Onboarding"))
            }
            if agentVersionIssue(provider, versionOutput: version.out + "\n" + version.err) != nil { return .tooOld }
        }
        guard risks(provider).isEmpty else { return .apiKeyOnly }
        return readStatus(provider, cli: cli, runner: runner)
    }

    private func readStatus(_ provider: AgentProvider, cli: String, runner: any CommandRunner) -> OnboardingState {
        let status = runner.run([cli] + provider.statusArguments, in: home)
        let output = provider == .claudeAgent && !status.out.isEmpty ? status.out : status.out + "\n" + status.err
        if status.status == 0 || status.status == 1 {
            switch loginState(provider: provider, statusOutput: output, exitCode: status.status) {
            case .connected: return .connected
            case .signedOut: return .needsLogin
            case .apiKeyLogin: return .apiKeyOnly
            case .unknown: break
            }
        }
        return .failed(coreText("Could not verify sign-in. Check the CLI in Terminal, then retry.", table: "Onboarding"))
    }

    public func connect(
        _ provider: AgentProvider,
        allowsAntigravity: Bool = false,
        onChange: @Sendable (OnboardingState) async -> Void
    ) async -> OnboardingState {
        guard provider != .antigravity || allowsAntigravity else { return .needsConsent }
        let runner = runner(provider)
        let cli: String
        if let installed = locate(provider) {
            cli = installed
        } else {
            guard let command = installCommand(provider) else {
                return .failed(coreText("Install npm or Homebrew in Terminal, then retry.", table: "Onboarding"))
            }
            await onChange(.installing)
            let result = await runCommand(command, runner: runner)
            guard result.status == 0, let installed = locate(provider) else {
                return .failed(coreText("Installation failed. Install the CLI in Terminal, then retry.", table: "Onboarding"))
            }
            cli = installed
        }

        let state = await Task.detached { inspect(provider, cli: cli, runner: runner) }.value
        guard state == .needsLogin else { return state }
        await onChange(.needsLogin)
        await onChange(.loggingIn)
        return await waitForLogin(provider, cli: cli, runner: runner)
    }

    private func waitForLogin(_ provider: AgentProvider, cli: String, runner: any CommandRunner) async -> OnboardingState {
        let result = Mutex<Int32?>(nil)
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(300)
        // The browser can finish while the CLI command is still running.
        DispatchQueue.global(qos: .userInitiated).async {
            let status = runner.run([cli] + provider.loginArguments, in: home).status
            result.withLock { $0 = status }
        }
        for _ in 0..<150 {
            await pause(.seconds(2))
            guard clock.now < deadline, !Task.isCancelled else { break }
            let state = await Task.detached { readStatus(provider, cli: cli, runner: runner) }.value
            guard clock.now < deadline else { break }
            if state == .connected || state == .apiKeyOnly { return state }
            if let exit = result.withLock({ $0 }), exit != 0 {
                return .failed(coreText("Sign-in did not complete. Retry and finish signing in with your subscription.", table: "Onboarding"))
            }
        }
        return .failed(coreText("Sign-in timed out. Finish signing in in your browser, then retry.", table: "Onboarding"))
    }

    private func runCommand(_ arguments: [String], runner: any CommandRunner) async -> CommandResult {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: runner.run(arguments, in: home))
            }
        }
    }
}

#if os(macOS) || os(Linux)
extension Onboarding {
    public static func live() -> Self {
        Self(runner: { OnboardingCommandRunner(provider: $0) })
    }
}

private struct OnboardingCommandRunner: CommandRunner {
    let provider: AgentProvider

    func run(_ args: [String], in dir: URL) -> CommandResult {
        let arguments = Array(args.dropFirst())
        let timeout: TimeInterval
        switch arguments {
        case provider.loginArguments: timeout = 300
        case provider.statusArguments, provider.versionArguments: timeout = 2
        default: timeout = 600
        }
        let environment = agentChildEnvironment(base: ProcessInfo.processInfo.environment, provider: provider)
        // Keep a launch from Terminal from picking up the current project's CLI configuration.
        let command = ["-c", "cd -- \"$1\" && shift && exec \"$@\"", "cherry-onboarding", dir.path] + args
        return runTool("/bin/bash", command, timeout: timeout, environment: environment)
            ?? CommandResult(status: 124, out: "", err: "")
    }
}
#endif
