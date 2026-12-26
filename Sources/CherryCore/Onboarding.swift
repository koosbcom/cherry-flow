import Foundation
import Synchronization

/// What one onboarding button connects. GitHub joins in a later step.
public enum OnboardingTarget: Hashable, Sendable {
    case agent(AgentProvider)

    public static let all: [OnboardingTarget] = AgentProvider.allCases.map { .agent($0) }

    public var provider: AgentProvider {
        switch self {
        case .agent(let provider): provider
        }
    }
}

/// A sign-in in progress: the events to show (the page, then the end) and a way to stop it.
public struct LoginSession: Sendable {
    public let events: AsyncStream<LoginEvent>
    public let cancel: @Sendable () -> Void
    private let id = UUID()

    public init(events: AsyncStream<LoginEvent>, cancel: @escaping @Sendable () -> Void) {
        self.events = events
        self.cancel = cancel
    }
}

extension LoginSession: Equatable {
    public static func == (lhs: LoginSession, rhs: LoginSession) -> Bool { lhs.id == rhs.id }
}

public enum OnboardingState: Equatable, Sendable {
    case needsConsent
    case notFound
    case installing
    case updating
    /// Settings that would bill a paid key; the person confirms once, then `applyFix` runs.
    case needsFix([ConfigIssue])
    case fixing
    case needsLogin
    case waitingForLogin(LoginSession)
    case connected
    case problem(OnboardingProblem)
}

public func onboardingNeeded(connected: [AgentProvider]) -> Bool { connected.isEmpty }

public func finishOnboarding(settings: inout AppSettings, connected: [AgentProvider]) {
    guard !onboardingNeeded(connected: connected) else { return }
    let providers = AgentProvider.allCases.filter(connected.contains)
    applyAutoModels(&settings, connected: providers.map(\.rawValue))
}

/// Installs or updates with `AgentSetup`; returns the ready CLI's path.
public typealias OnboardingSetup = @Sendable (
    AgentProvider, _ progress: @Sendable (AgentSetupStep) async -> Void
) async -> Result<String, OnboardingProblem>

/// Takes a provider from nothing to Connected: internet check, install or update, one confirmed settings fix, then sign-in.
/// Fixes the person confirmed are kept in memory for this instance only, so a new onboarding asks again.
public struct Onboarding: Sendable {
    private let runner: @Sendable (AgentProvider) -> any CommandRunner
    private let locate: @Sendable (AgentProvider) -> String?
    private let connectivity: any ConnectivityProbe
    private let setup: OnboardingSetup
    private let status: @Sendable (AgentProvider, String) -> AgentLoginState
    private let issues: @Sendable (AgentProvider, AgentLoginState) -> [ConfigIssue]
    private let fix: @Sendable ([ConfigIssue]) throws -> Void
    private let login: @Sendable (AgentProvider, String) -> LoginSession
    private let home: URL
    private let memory = Memory()

    /// Fixes confirmed in this session and the CLI each target was last made ready with. Never written to disk.
    private final class Memory: Sendable {
        let confirmedFixes = Mutex<[OnboardingTarget: Set<ConfigIssue>]>([:])
        let ready = Mutex<[OnboardingTarget: String]>([:])
    }

    /// `status` reads the provider's sign-in; `issues` lists paid-key settings for that sign-in; `fix` copies and fixes them;
    /// `login` starts the official sign-in with the given CLI.
    init(
        runner: @escaping @Sendable (AgentProvider) -> any CommandRunner,
        locate: @escaping @Sendable (AgentProvider) -> String?,
        connectivity: any ConnectivityProbe,
        setup: @escaping OnboardingSetup,
        status: (@Sendable (AgentProvider, String) -> AgentLoginState)? = nil,
        issues: (@Sendable (AgentProvider, AgentLoginState) -> [ConfigIssue])? = nil,
        fix: (@Sendable ([ConfigIssue]) throws -> Void)? = nil,
        login: @escaping @Sendable (AgentProvider, String) -> LoginSession,
        home: URL = defaultHome
    ) {
        self.runner = runner
        self.locate = locate
        self.connectivity = connectivity
        self.setup = setup
        let readStatus = status ?? { provider, cli in readLoginState(provider, cli: cli, runner: runner(provider), home: home) }
        self.status = readStatus
        self.issues = issues ?? { provider, login in configIssues(provider, home: home, login: login) }
        self.fix = fix ?? { issues in
            guard let provider = issues.first?.provider else { return }
            try backupAndFix(issues, home: home, runner: runner(provider))
        }
        self.login = login
        self.home = home
    }

    /// Reads where each target stands without installing, fixing or signing in anything.
    public func inspect(_ target: OnboardingTarget, allowsAntigravity: Bool = false) -> OnboardingState {
        let provider = target.provider
        guard provider != .antigravity || allowsAntigravity else { return .needsConsent }
        // Missing or below the minimum version: one click installs a copy that works.
        guard let cli = locate(provider), versionWorks(provider, cli: cli) else { return .notFound }
        let login = status(provider, cli)
        let found = issues(provider, login)
        if needsConfirmation(found, for: target) { return .needsFix(found) }
        return login == .connected ? .connected : .needsLogin
    }

    /// Steps 1 to 4: internet, install or update, settings check, sign-in. Returns `.needsFix` and stops when a setting needs
    /// the person's confirmation; `applyFix` then carries on.
    public func connect(
        _ target: OnboardingTarget,
        allowsAntigravity: Bool = false,
        onChange: @escaping @Sendable (OnboardingState) async -> Void
    ) async -> OnboardingState {
        let provider = target.provider
        guard provider != .antigravity || allowsAntigravity else { return .needsConsent }
        guard await connectivity.isOnline() else { return .problem(.offline) }
        let cli: String
        switch await setup(provider, { step in await onChange(step == .installing ? .installing : .updating) }) {
        case .failure(let problem): return .problem(problem)
        case .success(let ready): cli = ready
        }
        memory.ready.withLock { $0[target] = cli }
        let (status, issues) = (status, issues)
        let login = await Task.detached { status(provider, cli) }.value
        let found = await Task.detached { issues(provider, login) }.value
        if needsConfirmation(found, for: target) { return .needsFix(found) }
        return await signIn(target, cli: cli, current: login, onChange: onChange)
    }

    /// The person confirmed the fix: copies and fixes the settings, remembers the confirmation for this session, then signs in.
    public func applyFix(
        _ target: OnboardingTarget,
        onChange: @escaping @Sendable (OnboardingState) async -> Void
    ) async -> OnboardingState {
        let provider = target.provider
        guard let cli = memory.ready.withLock({ $0[target] }) else {
            return await connect(target, allowsAntigravity: true, onChange: onChange)
        }
        await onChange(.fixing)
        let (status, issues, fix) = (status, issues, fix)
        let found = await Task.detached { issues(provider, status(provider, cli)) }.value
        do {
            try await Task.detached { try fix(found) }.value
        } catch {
            return .problem(.configNotSaved)
        }
        memory.confirmedFixes.withLock { $0[target, default: []].formUnion(found) }
        let login = await Task.detached { status(provider, cli) }.value
        return await signIn(target, cli: cli, current: login, onChange: onChange)
    }

    /// Try again: starts over from the internet check.
    public func retry(
        _ target: OnboardingTarget,
        allowsAntigravity: Bool = false,
        onChange: @escaping @Sendable (OnboardingState) async -> Void
    ) async -> OnboardingState {
        await connect(target, allowsAntigravity: allowsAntigravity, onChange: onChange)
    }

    /// True when some current issue has not been confirmed in this session.
    private func needsConfirmation(_ found: [ConfigIssue], for target: OnboardingTarget) -> Bool {
        guard !found.isEmpty else { return false }
        let confirmed = memory.confirmedFixes.withLock { $0[target] ?? [] }
        return !Set(found).isSubset(of: confirmed)
    }

    private func versionWorks(_ provider: AgentProvider, cli: String) -> Bool {
        guard provider.minimumVersion != nil else { return true }
        let version = runner(provider).run([cli] + provider.versionArguments, in: home)
        return version.status == 0 && !agentNeedsUpdate(provider, versionOutput: version.out + "\n" + version.err)
    }

    /// Step 4. The capture's events are passed on to the session the screen reads; the last one settles the state.
    private func signIn(
        _ target: OnboardingTarget,
        cli: String,
        current: AgentLoginState,
        onChange: @Sendable (OnboardingState) async -> Void
    ) async -> OnboardingState {
        if current == .connected { return .connected }
        let capture = login(target.provider, cli)
        let (events, forward) = AsyncStream<LoginEvent>.makeStream()
        await onChange(.waitingForLogin(LoginSession(events: events, cancel: capture.cancel)))
        return await withTaskCancellationHandler {
            defer { forward.finish() }
            for await event in capture.events {
                forward.yield(event)
                switch event {
                case .connected: return .connected
                case .problem(let problem): return .problem(problem)
                case .open, .deviceCode: continue
                }
            }
            return .problem(Task.isCancelled ? .loginCancelled : .loginFailed)
        } onCancel: {
            capture.cancel()
        }
    }
}

/// The provider's own status check, read through `loginState`. Output is read and dropped.
func readLoginState(_ provider: AgentProvider, cli: String, runner: any CommandRunner, home: URL) -> AgentLoginState {
    let status = runner.run([cli] + provider.statusArguments, in: home)
    guard status.status == 0 || status.status == 1 else { return .unknown("") }
    let output = provider == .claudeAgent && !status.out.isEmpty ? status.out : status.out + "\n" + status.err
    return loginState(provider: provider, statusOutput: output, exitCode: status.status)
}

#if os(macOS) || os(Linux)
extension Onboarding {
    public static func live() -> Self {
        let setup = AgentSetup()
        let runner: @Sendable (AgentProvider) -> any CommandRunner = { OnboardingCommandRunner(provider: $0) }
        return Self(
            runner: runner,
            locate: { locateAgentCLI($0) },
            connectivity: liveConnectivityProbe(),
            setup: { provider, progress in await setup.ensureReady(provider, progress: progress) },
            login: { provider, cli in
                captureLogin(provider, cli: cli, process: LiveLoginProcess()) { _ in
                    readLoginState(provider, cli: cli, runner: runner(provider), home: defaultHome)
                }
            }
        )
    }

    /// Starts `LoginCapture` for `provider` with the CLI `setup` made ready. One capture per sign-in.
    static func captureLogin(
        _ provider: AgentProvider,
        cli: String,
        process: any LoginProcess,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        pause: @escaping @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) },
        status: @escaping @Sendable (LoginTarget) -> AgentLoginState
    ) -> LoginSession {
        let capture = LoginCapture()
        let events = capture.start(
            .agent(provider),
            tools: LoginTools(path: { _ in cli }, environment: environment),
            process: process,
            status: { target in await Task.detached { status(target) }.value },
            pause: pause
        )
        return LoginSession(events: events, cancel: { capture.cancel() })
    }
}

private func liveConnectivityProbe() -> any ConnectivityProbe {
    #if canImport(Network)
    NetworkConnectivityProbe()
    #else
    AssumeOnline()
    #endif
}

/// Where there is no network monitor, the install's own download tells an offline Mac apart.
private struct AssumeOnline: ConnectivityProbe {
    func isOnline() async -> Bool { true }
}

private struct OnboardingCommandRunner: CommandRunner {
    let provider: AgentProvider

    func run(_ args: [String], in dir: URL) -> CommandResult {
        let arguments = Array(args.dropFirst())
        let timeout: TimeInterval
        switch arguments {
        case provider.statusArguments, provider.versionArguments: timeout = 2
        default: timeout = 600
        }
        let environment = agentChildEnvironment(base: ProcessInfo.processInfo.environment, provider: provider)
        // Keep a launch from a shell from picking up the current project's CLI configuration.
        let command = ["-c", "cd -- \"$1\" && shift && exec \"$@\"", "cherry-onboarding", dir.path] + args
        return runTool("/bin/bash", command, timeout: timeout, environment: environment)
            ?? CommandResult(status: 124, out: "", err: "")
    }
}
#endif
