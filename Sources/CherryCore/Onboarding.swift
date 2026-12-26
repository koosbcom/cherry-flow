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

    /// Fixes confirmed in this session, the issues last shown with `.needsFix` (what Fix confirms), and the CLI each target
    /// was last made ready with. Never written to disk.
    private final class Memory: Sendable {
        let confirmedFixes = Mutex<[OnboardingTarget: Set<ConfigIssue>]>([:])
        let shown = Mutex<[OnboardingTarget: Set<ConfigIssue>]>([:])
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
        if !unconfirmed(found, for: target).isEmpty { return askToFix(found, for: target) }
        return login == .connected ? .connected : .needsLogin
    }

    /// Steps 1 to 4: internet, install or update, settings check, sign-in. Returns `.needsFix` and stops when a setting needs
    /// the person's confirmation; `applyFix` then carries on.
    public func connect(
        _ target: OnboardingTarget,
        allowsAntigravity: Bool = false,
        onChange: @escaping @Sendable (OnboardingState) async -> Void
    ) async -> OnboardingState {
        guard target.provider != .antigravity || allowsAntigravity else { return .needsConsent }
        switch await prepare(target, onChange: onChange) {
        case .failure(let problem): return .problem(problem)
        case .success(let cli): return await checkSettingsThenSignIn(target, cli: cli, onChange: onChange)
        }
    }

    /// The person confirmed the issues last shown with `.needsFix`: copies and fixes only those, remembers the confirmation
    /// for this session, then signs in. An issue that was not shown is asked about first.
    public func applyFix(
        _ target: OnboardingTarget,
        allowsAntigravity: Bool = false,
        onChange: @escaping @Sendable (OnboardingState) async -> Void
    ) async -> OnboardingState {
        let provider = target.provider
        guard provider != .antigravity || allowsAntigravity else { return .needsConsent }
        let shown = memory.shown.withLock { $0[target] ?? [] }
        // Nothing was shown, so nothing was confirmed: the normal flow asks when there is something to fix.
        guard !shown.isEmpty else { return await connect(target, allowsAntigravity: allowsAntigravity, onChange: onChange) }
        // `inspect` can show the question before anything was installed or updated.
        let cli: String
        if let ready = memory.ready.withLock({ $0[target] }) {
            cli = ready
        } else {
            switch await prepare(target, onChange: onChange) {
            case .failure(let problem): return .problem(problem)
            case .success(let ready): cli = ready
            }
        }
        if Task.isCancelled { return .problem(.loginCancelled) }
        await onChange(.fixing)
        let (status, issues) = (status, issues)
        let found = await Task.detached { issues(provider, status(provider, cli)) }.value
        let approved = found.filter(shown.contains)
        if let problem = await runFix(approved) { return .problem(problem) }
        // Only what was fixed counts as confirmed: a shown issue that had already gone was never fixed.
        memory.confirmedFixes.withLock { $0[target, default: []].formUnion(approved) }
        memory.shown.withLock { $0[target] = nil }
        return await checkSettingsThenSignIn(target, cli: cli, onChange: onChange)
    }

    /// Try again: starts over from the internet check.
    public func retry(
        _ target: OnboardingTarget,
        allowsAntigravity: Bool = false,
        onChange: @escaping @Sendable (OnboardingState) async -> Void
    ) async -> OnboardingState {
        await connect(target, allowsAntigravity: allowsAntigravity, onChange: onChange)
    }

    /// Steps 1 and 2: internet, then install or update.
    private func prepare(
        _ target: OnboardingTarget,
        onChange: @escaping @Sendable (OnboardingState) async -> Void
    ) async -> Result<String, OnboardingProblem> {
        guard await connectivity.isOnline() else { return .failure(.offline) }
        let result = await setup(target.provider) { step in await onChange(step == .installing ? .installing : .updating) }
        if case let .success(cli) = result { memory.ready.withLock { $0[target] = cli } }
        return result
    }

    /// Steps 3 and 4. A new issue stops at `.needsFix`. Issues all confirmed earlier in this session came back: they are
    /// fixed again without asking, before the sign-in, which would otherwise stop at the key sign-in.
    private func checkSettingsThenSignIn(
        _ target: OnboardingTarget,
        cli: String,
        onChange: @escaping @Sendable (OnboardingState) async -> Void
    ) async -> OnboardingState {
        let provider = target.provider
        let (status, issues) = (status, issues)
        if Task.isCancelled { return .problem(.loginCancelled) }
        let before = await Task.detached { status(provider, cli) }.value
        let found = await Task.detached { issues(provider, before) }.value
        if !unconfirmed(found, for: target).isEmpty { return askToFix(found, for: target) }
        guard !found.isEmpty else { return await signIn(target, cli: cli, current: before, onChange: onChange) }
        await onChange(.fixing)
        if let problem = await runFix(found) { return .problem(problem) }
        let after = await Task.detached { status(provider, cli) }.value
        return await signIn(target, cli: cli, current: after, onChange: onChange)
    }

    /// Copies and fixes `found`; nil when it worked or there was nothing to fix. Nothing starts once the onboarding was
    /// closed, and fixes from every onboarding run one at a time, so a closed one cannot overlap a reopened one.
    private func runFix(_ found: [ConfigIssue]) async -> OnboardingProblem? {
        guard !found.isEmpty else { return nil }
        if Task.isCancelled { return .loginCancelled }
        let fix = fix
        // Set when the onboarding closes while this fix waits for another one; checked again once the lock is ours.
        let cancelled = Mutex(false)
        do {
            let ran = try await withTaskCancellationHandler {
                try await Task.detached { () throws -> Bool in
                    try onboardingFixLock.withLock { _ in
                        if cancelled.withLock({ $0 }) { return false }
                        try fix(found)
                        return true
                    }
                }.value
            } onCancel: {
                cancelled.withLock { $0 = true }
            }
            return ran ? nil : .loginCancelled
        } catch {
            return .configNotSaved
        }
    }

    /// Remembers what the person is asked about, so Fix applies exactly that.
    private func askToFix(_ found: [ConfigIssue], for target: OnboardingTarget) -> OnboardingState {
        memory.shown.withLock { $0[target] = Set(found) }
        return .needsFix(found)
    }

    /// The current issues not confirmed in this session.
    private func unconfirmed(_ found: [ConfigIssue], for target: OnboardingTarget) -> [ConfigIssue] {
        let confirmed = memory.confirmedFixes.withLock { $0[target] ?? [] }
        return found.filter { !confirmed.contains($0) }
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
        // The onboarding was closed: no new sign-in starts.
        if Task.isCancelled { return .problem(.loginCancelled) }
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

/// Settings fixes from every onboarding instance run one at a time.
private let onboardingFixLock = Mutex(())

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
