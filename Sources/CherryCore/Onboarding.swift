import Foundation
import Synchronization

/// What one onboarding button connects: an agent provider, or GitHub (git and gh), which is optional.
public enum OnboardingTarget: Hashable, Sendable {
    case agent(AgentProvider)
    case github

    /// The three agents, then GitHub.
    public static let all: [OnboardingTarget] = AgentProvider.allCases.map { .agent($0) } + [.github]

    /// The agent this target connects; nil for GitHub.
    public var provider: AgentProvider? {
        switch self {
        case .agent(let provider): provider
        case .github: nil
        }
    }
}

/// The agents shown as Connected. GitHub never counts: Finish needs at least one agent.
public func connectedAgents(_ states: [OnboardingTarget: OnboardingState]) -> [AgentProvider] {
    AgentProvider.allCases.filter { states[.agent($0)] == .connected }
}

/// A sign-in in progress: the events to show (the page, then the end) and a way to stop it.
public struct LoginSession: Sendable {
    public let events: AsyncStream<LoginEvent>
    public let cancel: @Sendable () -> Void
    /// Returns once the sign-in's command and status checks have ended, after a cancel or its last event.
    public let ended: @Sendable () async -> Void
    private let id = UUID()

    public init(events: AsyncStream<LoginEvent>, cancel: @escaping @Sendable () -> Void, ended: @escaping @Sendable () async -> Void = {}) {
        self.events = events
        self.cancel = cancel
        self.ended = ended
    }
}

extension LoginSession: Equatable {
    public static func == (lhs: LoginSession, rhs: LoginSession) -> Bool { lhs.id == rhs.id }
}

public enum OnboardingState: Equatable, Sendable {
    case needsConsent
    case notFound
    /// Apple's window to install git (the Command Line Tools) is open; the app waits for the person to finish it.
    case waitingForAppleTools
    case installing
    case updating
    /// Settings that would bill a paid key; the person confirms once, then `applyFix` runs.
    case needsFix([ConfigIssue])
    case fixing
    case needsLogin
    case waitingForLogin(LoginSession)
    case connected
    case problem(OnboardingProblem)
    /// `--onboarding-test` only: this target's sign-in could reach the person's real one, so it is not offered.
    case notAvailableInTestMode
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
    private let github: GitHubOnboarding
    private let home: URL
    /// False for a target `--onboarding-test` does not offer; asked before anything runs and again before a sign-in.
    private let available: @Sendable (OnboardingTarget) -> Bool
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
        github: GitHubOnboarding? = nil,
        home: URL = defaultHome,
        available: @escaping @Sendable (OnboardingTarget) -> Bool = { _ in true }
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
        self.github = github ?? GitHubOnboarding(setup: GitHubSetup(home: home.path))
        self.home = home
        self.available = available
    }

    /// Reads where each target stands without installing, fixing or signing in anything.
    public func inspect(_ target: OnboardingTarget, allowsAntigravity: Bool = false) -> OnboardingState {
        guard available(target) else { return .notAvailableInTestMode }
        guard let provider = target.provider else {
            let state = github.inspect()
            return available(target) ? state : .notAvailableInTestMode
        }
        guard provider != .antigravity || allowsAntigravity else { return .needsConsent }
        // Missing or below the minimum version: one click installs a copy that works.
        guard let cli = locate(provider), versionWorks(provider, cli: cli) else { return .notFound }
        let login = status(provider, cli)
        // The status check can be the first to find a sign-in from outside the test home.
        guard available(target) else { return .notAvailableInTestMode }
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
        guard available(target) else { return .notAvailableInTestMode }
        guard let provider = target.provider else { return await connectGitHub(onChange: onChange) }
        guard provider != .antigravity || allowsAntigravity else { return .needsConsent }
        switch await prepare(target, provider: provider, onChange: onChange) {
        case .failure(let problem): return .problem(problem)
        case .success(let cli): return await checkSettingsThenSignIn(target, provider: provider, cli: cli, onChange: onChange)
        }
    }

    /// The person confirmed the issues last shown with `.needsFix`: copies and fixes only those, remembers the confirmation
    /// for this session, then signs in. An issue that was not shown is asked about first.
    public func applyFix(
        _ target: OnboardingTarget,
        allowsAntigravity: Bool = false,
        onChange: @escaping @Sendable (OnboardingState) async -> Void
    ) async -> OnboardingState {
        guard available(target) else { return .notAvailableInTestMode }
        // GitHub has no settings to fix.
        guard let provider = target.provider else { return await connectGitHub(onChange: onChange) }
        guard provider != .antigravity || allowsAntigravity else { return .needsConsent }
        let shown = memory.shown.withLock { $0[target] ?? [] }
        // Nothing was shown, so nothing was confirmed: the normal flow asks when there is something to fix.
        guard !shown.isEmpty else { return await connect(target, allowsAntigravity: allowsAntigravity, onChange: onChange) }
        // `inspect` can show the question before anything was installed or updated.
        let cli: String
        if let ready = memory.ready.withLock({ $0[target] }) {
            cli = ready
        } else {
            switch await prepare(target, provider: provider, onChange: onChange) {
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
        return await checkSettingsThenSignIn(target, provider: provider, cli: cli, onChange: onChange)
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
        provider: AgentProvider,
        onChange: @escaping @Sendable (OnboardingState) async -> Void
    ) async -> Result<String, OnboardingProblem> {
        guard await connectivity.isOnline() else { return .failure(.offline) }
        let result = await setup(provider) { step in await onChange(step == .installing ? .installing : .updating) }
        if case let .success(cli) = result { memory.ready.withLock { $0[target] = cli } }
        return result
    }

    /// Steps 3 and 4. A new issue stops at `.needsFix`. Issues all confirmed earlier in this session came back: they are
    /// fixed again without asking, before the sign-in, which would otherwise stop at the key sign-in.
    private func checkSettingsThenSignIn(
        _ target: OnboardingTarget,
        provider: AgentProvider,
        cli: String,
        onChange: @escaping @Sendable (OnboardingState) async -> Void
    ) async -> OnboardingState {
        let (status, issues) = (status, issues)
        if Task.isCancelled { return .problem(.loginCancelled) }
        let before = await Task.detached { status(provider, cli) }.value
        let found = await Task.detached { issues(provider, before) }.value
        if !unconfirmed(found, for: target).isEmpty { return askToFix(found, for: target) }
        guard !found.isEmpty else { return await signIn(provider, cli: cli, current: before, onChange: onChange) }
        await onChange(.fixing)
        if let problem = await runFix(found) { return .problem(problem) }
        let after = await Task.detached { status(provider, cli) }.value
        return await signIn(provider, cli: cli, current: after, onChange: onChange)
    }

    /// Copies and fixes `found`; nil when it worked or there was nothing to fix. Nothing starts once the onboarding was
    /// closed, and fixes from every onboarding run one at a time, so a closed one cannot overlap a reopened one.
    private func runFix(_ found: [ConfigIssue]) async -> OnboardingProblem? {
        guard !found.isEmpty else { return nil }
        if Task.isCancelled { return .loginCancelled }
        let fix = fix
        // Set when the onboarding closes while this fix waits for another one; checked again once the lock is ours.
        let cancelled = FixCancel()
        do {
            let ran = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Bool, any Error>) in
                    // Waiting for another onboarding's fix blocks a thread, so it waits on a dispatch thread, never on
                    // one of the few threads Swift's tasks share: those must stay free for the rest of the app.
                    DispatchQueue.global(qos: .userInitiated).async {
                        continuation.resume(with: Result {
                            try onboardingFixLock.withLock { _ in
                                if cancelled.flag.withLock({ $0 }) { return false }
                                try fix(found)
                                return true
                            }
                        })
                    }
                }
            } onCancel: {
                cancelled.flag.withLock { $0 = true }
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
        _ provider: AgentProvider,
        cli: String,
        current: AgentLoginState,
        onChange: @Sendable (OnboardingState) async -> Void
    ) async -> OnboardingState {
        guard available(.agent(provider)) else { return .notAvailableInTestMode }
        if current == .connected { return .connected }
        return await follow(login(provider, cli), onChange: onChange)
    }

    /// Passes the capture's events on to the session the screen reads; the last one settles the state.
    private func follow(_ capture: @autoclosure () -> LoginSession, onChange: @Sendable (OnboardingState) async -> Void) async -> OnboardingState {
        // The onboarding was closed: no new sign-in starts.
        if Task.isCancelled { return .problem(.loginCancelled) }
        let capture = capture()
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

// MARK: GitHub

extension Onboarding {
    /// GitHub, from nothing to Connected: internet check, git (Apple's window when needed), gh, the official sign-in, then
    /// git pointed at that login. There is no settings step. Connected comes from gh's own check.
    private func connectGitHub(onChange: @escaping @Sendable (OnboardingState) async -> Void) async -> OnboardingState {
        guard await connectivity.isOnline() else { return .problem(.offline) }
        if Task.isCancelled { return .problem(.loginCancelled) }
        let github = github
        // The setup reports progress synchronously; the screen hears it in order, before the sign-in starts.
        let (steps, report) = AsyncStream<GitHubSetupProgress>.makeStream()
        let forward = Task {
            for await step in steps {
                await onChange(step == .waitingForAppleTools ? .waitingForAppleTools : .installing)
            }
        }
        let progress: @Sendable (GitHubSetupProgress) -> Void = { report.yield($0) }
        let ready: Result<String, OnboardingProblem>
        switch await github.setup.ensureGit(progress: progress) {
        case .failure(let problem): ready = .failure(problem)
        case .success: ready = await github.setup.ensureGH(progress: progress)
        }
        report.finish()
        await forward.value
        // Closed while Apple's window was open: the wait stopped because of the close, not because the tools failed.
        if Task.isCancelled { return .problem(.loginCancelled) }
        let gh: String
        switch ready {
        case .failure(let problem): return .problem(problem)
        case .success(let found): gh = found
        }
        let signedIn = await Task.detached { github.loggedIn() }.value
        guard available(.github) else { return .notAvailableInTestMode }
        if !signedIn {
            let ending = await follow(github.login(gh), onChange: onChange)
            guard ending == .connected else { return ending }
        }
        if Task.isCancelled { return .problem(.loginCancelled) }
        switch await Task.detached(operation: { github.setup.finishGitHubLogin() }).value {
        case .success: return .connected
        case .failure(let problem): return .problem(problem)
        }
    }
}

/// What GitHub's onboarding uses: the git and gh setup, gh's own sign-in check and the official sign-in with a given gh.
public struct GitHubOnboarding: Sendable {
    /// gh's sign-in for github.com, with only flags gh 2.40.0 and later know (no `--clipboard`). gh prints the one-time
    /// code and the page, which `LoginCapture` reads from its output.
    static let loginArguments = ["auth", "login", "--hostname", "github.com", "--web", "--git-protocol", "https"]
    static let host = "github.com"

    let setup: GitHubSetup
    let loggedIn: @Sendable () -> Bool
    let login: @Sendable (_ gh: String) -> LoginSession

    /// `loggedIn` defaults to `gh auth status --hostname github.com` through the setup's runner, logging only the result;
    /// `login` defaults to `LoginCapture` with `LoginTarget.github` and `loginArguments`.
    public init(
        setup: GitHubSetup,
        loggedIn: (@Sendable () -> Bool)? = nil,
        login: (@Sendable (_ gh: String) -> LoginSession)? = nil
    ) {
        self.init(setup: setup, loggedIn: loggedIn, login: login, process: nil)
    }

    /// `process` starts the sign-in command of the default `login`; tests pass a fake to see its arguments.
    init(
        setup: GitHubSetup,
        loggedIn: (@Sendable () -> Bool)?,
        login: (@Sendable (_ gh: String) -> LoginSession)?,
        process: (@Sendable () -> any LoginProcess)?
    ) {
        self.setup = setup
        let check = loggedIn ?? { Self.readLoggedIn(setup) }
        self.loggedIn = check
        self.login = login ?? { gh in
            #if os(macOS) || os(Linux)
            let source = Self.loginSource()
            return Onboarding.captureLogin(
                .github, cli: gh, process: process?() ?? LiveLoginProcess(), environment: setup.tools.childEnvironment(setup.environment),
                source: { _ in source }
            ) { _ in
                check() ? .connected : .signedOut
            }
            #else
            let (events, done) = AsyncStream<LoginEvent>.makeStream()
            done.yield(.problem(.loginFailed))
            done.finish()
            return LoginSession(events: events) {}
            #endif
        }
    }

    /// gh's sign-in source with `loginArguments`; the code and page are read from gh's output. `insecureStorage` adds
    /// gh's own option to keep the login in a plain file in its settings folder instead of the Keychain (test mode).
    static func loginSource(insecureStorage: Bool = false) -> LoginSource? {
        guard let source = toolSource(.gh).login else { return nil }
        return LoginSource(
            arguments: loginArguments + (insecureStorage ? ["--insecure-storage"] : []), urlCapture: source.urlCapture, needsEnter: source.needsEnter,
            opensSystemBrowser: source.opensSystemBrowser, callback: source.callback, allowedHosts: source.allowedHosts,
            window: source.window
        )
    }

    static func version(of gh: String, setup: GitHubSetup) -> [Int]? {
        let result = setup.runner.run([gh, "--version"], in: setup.workDir)
        return result.status == 0 ? GitHubSetup.ghVersion(result.out) : nil
    }

    /// gh's own check for github.com only: a login to another host (GitHub Enterprise) does not count. Only a fixed line
    /// is logged, never gh's output.
    static func readLoggedIn(_ setup: GitHubSetup) -> Bool {
        guard let gh = setup.tools.gh else {
            setup.log("gh not found")
            return false
        }
        let result = setup.runner.run([gh, "auth", "status", "--hostname", host], in: setup.workDir)
        setup.log(result.status == 0 ? "gh auth status: logged in" : "gh auth status: not logged in (exit \(result.status))")
        return result.status == 0
    }

    /// True when this gh is one of the credential helpers git really uses for https://github.com, as
    /// `gh auth setup-git` leaves it. Git reads `credential.helper` and `credential.https://github.com.helper` in config
    /// order and an empty value drops every helper before it, so a later empty entry undoes an earlier gh one.
    /// Read with the same home `finishGitHubLogin` writes to; output is read and dropped.
    func gitUsesGH(environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        guard let gh = setup.tools.gh,
              let git = GitHubSetup.readyGit(tools: setup.tools, runner: setup.runner, in: setup.workDir) else { return false }
        let home = setup.home
        let isolated = (home as NSString).standardizingPath != ((environment["HOME"] ?? NSHomeDirectory()) as NSString).standardizingPath
        let read = [git, "config", "-z", "--get-regexp", #"^credential\..*helper$"#]
        let homeURL = URL(fileURLWithPath: home, isDirectory: true)
        let command = isolated ? [
            "/usr/bin/env", "-u", "GIT_CONFIG", "HOME=\(home)",
            "GIT_CONFIG_GLOBAL=\(homeURL.appendingPathComponent(".gitconfig").path)",
            "XDG_CONFIG_HOME=\(homeURL.appendingPathComponent(".config").path)",
        ] + read : read
        let result = setup.runner.run(command, in: setup.workDir)
        guard result.status == 0 else { return false }
        return Self.effectiveHelpers(configZ: result.out).contains { Self.isHelper($0, for: gh) }
    }

    /// The helpers git runs for https://github.com, from `git config -z --get-regexp` output (entries end in NUL, the
    /// key and value are split by the first newline; a key with no value has no newline).
    static func effectiveHelpers(configZ: String) -> [String] {
        let applies: Set<String> = ["credential.helper", "credential.https://github.com.helper", "credential.https://github.com/.helper"]
        var helpers: [String] = []
        for entry in configZ.split(separator: "\0", omittingEmptySubsequences: true) {
            let parts = entry.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
            guard let key = parts.first.map({ String($0).lowercased() }), applies.contains(key) else { continue }
            let value = parts.count > 1 ? String(parts[1]) : ""
            if value.isEmpty { helpers.removeAll() } else { helpers.append(value) }
        }
        return helpers
    }

    /// True for `!<gh> auth git-credential` (the path shell-quoted as gh writes it) naming this gh, through links.
    static func isHelper(_ value: String, for gh: String) -> Bool {
        guard value.hasPrefix("!"), let words = shellWords(String(value.dropFirst())), words.count == 3,
              words[1] == "auth", words[2] == "git-credential" else { return false }
        func resolved(_ path: String) -> String { URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path }
        return resolved(words[0]) == resolved(gh)
    }

    /// Splits a command line the way a POSIX shell does for plain words, single and double quotes and backslashes;
    /// nil for an unfinished quote.
    static func shellWords(_ line: String) -> [String]? {
        var words: [String] = [], current = "", inWord = false
        var quote: Character?
        var escaped = false
        for char in line {
            if escaped {
                current.append(char); escaped = false; inWord = true
            } else if let open = quote {
                if char == open { quote = nil } else if char == "\\" && open == "\"" { escaped = true } else { current.append(char) }
            } else if char == "'" || char == "\"" {
                quote = char; inWord = true
            } else if char == "\\" {
                escaped = true
            } else if char == " " || char == "\t" {
                if inWord { words.append(current); current = ""; inWord = false }
            } else {
                current.append(char); inWord = true
            }
        }
        guard quote == nil, !escaped else { return nil }
        if inWord { words.append(current) }
        return words
    }

    /// Where GitHub stands without installing or signing in: git and a recent gh present, then gh's check for github.com,
    /// then git pointed at that login. Signed in but git not set up stays actionable: a click runs the setup again.
    func inspect() -> OnboardingState {
        guard GitHubSetup.readyGit(tools: setup.tools, runner: setup.runner, in: setup.workDir) != nil,
              let gh = setup.tools.gh else { return .notFound }
        guard let found = Self.version(of: gh, setup: setup), GitHubSetup.atLeastMinimum(found) else { return .notFound }
        return loggedIn() && gitUsesGH(environment: setup.environment) ? .connected : .needsLogin
    }
}

/// Settings fixes from every onboarding instance run one at a time.
private let onboardingFixLock = Mutex(())

/// Set when the onboarding closes while its fix waits for another one.
private final class FixCancel: Sendable {
    let flag = Mutex(false)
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
    /// The onboarding the app uses. With `testMode`, every part of it works on that test home instead (`--onboarding-test`).
    public static func live(testMode: OnboardingTestMode? = nil) -> Self {
        if let testMode { return testMode.onboarding(pieces: .live, base: ProcessInfo.processInfo.environment) }
        let setup = AgentSetup()
        let github = GitHubOnboarding(setup: GitHubSetup(log: logLoginLine))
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
            },
            github: github
        )
    }

    /// Starts `LoginCapture` for `provider` with the CLI `setup` made ready. One capture per sign-in.
    static func captureLogin(
        _ provider: AgentProvider,
        cli: String,
        process: any LoginProcess,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        pause: @escaping @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) },
        scratch: URL? = nil,
        status: @escaping @Sendable (LoginTarget) -> AgentLoginState
    ) -> LoginSession {
        captureLogin(.agent(provider), cli: cli, process: process, environment: environment, pause: pause, scratch: scratch, status: status)
    }

    /// The same for any sign-in target: an agent or GitHub's gh.
    static func captureLogin(
        _ target: LoginTarget,
        cli: String,
        process: any LoginProcess,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        pause: @escaping @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) },
        source: @escaping @Sendable (ManagedTool) -> LoginSource? = { toolSource($0).login },
        scratch: URL? = nil,
        status: @escaping @Sendable (LoginTarget) -> AgentLoginState
    ) -> LoginSession {
        let capture = LoginCapture()
        let events = capture.start(
            target,
            tools: LoginTools(path: { _ in cli }, source: source, environment: environment, scratch: scratch),
            process: process,
            status: { target in await Task.detached { status(target) }.value },
            pause: pause
        )
        return LoginSession(events: events, cancel: { capture.cancel() }, ended: { await capture.ended() })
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

struct OnboardingCommandRunner: CommandRunner {
    let provider: AgentProvider
    /// What the command runs with before `agentChildEnvironment`; nil for the app's own.
    var environment: [String: String]?

    func run(_ args: [String], in dir: URL) -> CommandResult {
        let arguments = Array(args.dropFirst())
        let timeout: TimeInterval
        switch arguments {
        case provider.statusArguments, provider.versionArguments: timeout = 2
        default: timeout = 600
        }
        let environment = agentChildEnvironment(base: self.environment ?? ProcessInfo.processInfo.environment, provider: provider)
        // Keep a launch from a shell from picking up the current project's CLI configuration.
        let command = ["-c", "cd -- \"$1\" && shift && exec \"$@\"", "cherry-onboarding", dir.path] + args
        return runTool("/bin/bash", command, timeout: timeout, environment: environment)
            ?? CommandResult(status: 124, out: "", err: "")
    }
}
#endif
