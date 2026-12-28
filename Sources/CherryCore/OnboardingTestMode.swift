import Foundation
import Synchronization

// CF-650: `--onboarding-test` opens only the Provider setup, on a new and empty test home in
// `~/Library/Caches/Cherry Flow/onboarding-test/<run>`, so S1 to S5 can be tried on the person's own Mac account as if
// the Mac were new, without touching their real settings.
//
// Where each CLI keeps its sign-in in this mode (measured by item name only, never by value):
// - Codex: its own file option, `cli_auth_credentials_store = "file"`, written into the test home's `config.toml`. It
//   signs in with `codex login --device-auth`, which opens no browser: the page and code go to the app's own window.
// - gh: its own file option, `gh auth login --insecure-storage`: the login goes to `hosts.yml` in the test home.
// - Claude Code and Antigravity: they keep their sign-in in the Keychain with no file option, so they are not offered
//   and nothing of theirs runs, not even a status check.
// If a CLI still finds a sign-in the test home never made, that provider stops being offered too.
// GitHub uses the Mac's own git; without it GitHub is not offered, because Apple's installer changes the Mac.

/// The environment variable that tells `agentChildEnvironment` the PATH is already the test home's.
let onboardingTestMarker = "CHERRY_FLOW_ONBOARDING_TEST"

public struct OnboardingTestError: Error, Equatable, CustomStringConvertible {
    public let message: String
    public var description: String { message }
}

/// One test run: its test home and everything the onboarding uses inside it.
public struct OnboardingTestMode: Sendable {
    public static let flag = "--onboarding-test"

    /// The folder every run lives in: `~/Library/Caches/Cherry Flow/onboarding-test`.
    public let root: URL
    /// This run's test home, the `HOME` of everything the onboarding runs.
    public let home: URL
    /// The person's home, where the folders leading to `root` start.
    private let realHome: URL
    private let memory = SignIns()
    /// Runs between the checks on the folders and the change made in them. Only tests set it, to move a folder there.
    var racing: @Sendable () -> Void = {}

    /// Sign-ins made in this run, the targets whose CLI found one the test home never made, and the run folder made.
    private final class SignIns: Sendable {
        let made = Mutex<Set<OnboardingTarget>>([])
        let fromOutside = Mutex<Set<OnboardingTarget>>([])
        let created = Mutex<[Int]?>(nil)
    }

    /// The folders between the person's home and `root`, which must all be real folders, never links.
    private static let rootPath = ["Library", "Caches", "Cherry Flow", "onboarding-test"]

    /// Claude Code and Antigravity keep their sign-in in the Keychain with no file option.
    public static let unavailableProviders: Set<AgentProvider> = [.claudeAgent, .antigravity]

    public init(realHome: URL = defaultHome, run: String) {
        self.realHome = realHome
        root = realHome.appendingPathComponent(Self.rootPath.joined(separator: "/"), isDirectory: true)
        home = root.appendingPathComponent(run, isDirectory: true)
    }

    /// True when every folder from the home to `root` that exists is a real folder, not a link; with `complete`, they
    /// must all exist too.
    private func rootIsReal(complete: Bool) -> Bool {
        var folder = realHome
        for name in Self.rootPath {
            folder = folder.appendingPathComponent(name, isDirectory: true)
            var info = stat()
            guard lstat(folder.path, &info) == 0 else { return !complete && errno == ENOENT }
            guard info.st_mode & S_IFMT == S_IFDIR else { return false }
        }
        return true
    }

    /// True when the app was opened with `--onboarding-test`.
    public static func requested(_ arguments: [String]) -> Bool {
        arguments.dropFirst().contains(flag)
    }

    /// A new name for each run: the date and time, then a random part, so two runs never share a folder.
    public static func runName(now: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: now) + "-" + UUID().uuidString.prefix(8).lowercased()
    }

    /// The test home's temporary folder, for downloads and the sign-in page's helper.
    public var temporary: URL { home.appendingPathComponent("tmp", isDirectory: true) }

    /// Where Finish saves the settings in this mode.
    public var settingsFile: URL {
        home.appendingPathComponent("Library/Application Support/Cherry Flow/settings.json")
    }

    /// The only folders tools are looked for in: the test home's tools folder, its `~/.local/bin`, and the system's
    /// `/usr/bin` for git. Homebrew, `/usr/local/bin` and the person's PATH are left out.
    public var toolRoots: [String] {
        [appToolsDirectory(home: home.path).path, home.appendingPathComponent(".local/bin").path, "/usr/bin"]
    }

    public func locate(_ provider: AgentProvider) -> String? {
        ToolPaths.locate(provider.binary, in: toolRoots)
    }

    /// Makes the test home, new and empty, only this user can open it. A run that already exists is refused.
    public func create() throws {
        let files = FileManager.default
        // A link anywhere on the way would send the test home, and later Delete test data, somewhere else.
        guard rootIsReal(complete: false) else { throw OnboardingTestError(message: "The test folder leads somewhere else.") }
        try files.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard rootIsReal(complete: true) else { throw OnboardingTestError(message: "The test folder leads somewhere else.") }
        racing()
        guard mkdir(home.path, 0o700) == 0 else {
            throw OnboardingTestError(message: "The test home could not be made: \(String(cString: strerror(errno)))")
        }
        var info = stat()
        guard lstat(home.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else {
            throw OnboardingTestError(message: "The test home could not be made.")
        }
        memory.created.withLock { $0 = [Int(info.st_dev), Int(info.st_ino)] }
        for folder in [temporary, home.appendingPathComponent(".config", isDirectory: true), home.appendingPathComponent(".codex", isDirectory: true)] {
            try files.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        // Codex's own option to keep its sign-in in a file, never the Keychain.
        let config = "cli_auth_credentials_store = \"file\"\nmcp_oauth_credentials_store = \"file\"\n"
        try Data(config.utf8).write(to: home.appendingPathComponent(".codex/config.toml"), options: .withoutOverwriting)
    }

    /// Variables kept from the app's own environment; everything else, keys and tokens included, is left out.
    static let keptVariables: Set<String> = ["USER", "LOGNAME", "SHELL", "LANG", "LC_ALL", "LC_CTYPE", "LC_MESSAGES", "TERM", "__CF_USER_TEXT_ENCODING"]

    /// What every child process runs with: a few harmless variables from `base`, every settings folder inside the test
    /// home, and a PATH of `toolRoots` and the system's folders. No key or token from `base` gets through.
    public func environment(base: [String: String]) -> [String: String] {
        var environment = base.filter { Self.keptVariables.contains($0.key) }
        let inside = { (path: String) in home.appendingPathComponent(path).path }
        environment["HOME"] = home.path
        environment["TMPDIR"] = temporary.path
        environment["CLAUDE_CONFIG_DIR"] = inside(".claude")
        environment["CODEX_HOME"] = inside(".codex")
        environment["GH_CONFIG_DIR"] = inside(".config/gh")
        environment["XDG_CONFIG_HOME"] = inside(".config")
        environment["XDG_CACHE_HOME"] = inside(".cache")
        environment["XDG_DATA_HOME"] = inside(".local/share")
        environment["XDG_STATE_HOME"] = inside(".local/state")
        environment["GIT_CONFIG_GLOBAL"] = inside(".gitconfig")
        environment["PATH"] = (toolRoots + ["/bin", "/usr/sbin", "/sbin"]).joined(separator: ":")
        environment[onboardingTestMarker] = home.path
        return environment
    }

    /// False for Antigravity, which has no file option for its sign-in, and for a target whose CLI found a sign-in
    /// this run never made: it read one from outside the test home.
    public func available(_ target: OnboardingTarget) -> Bool {
        if let provider = target.provider, Self.unavailableProviders.contains(provider) { return false }
        return !memory.fromOutside.withLock { $0.contains(target) }
    }

    /// Codex's own device sign-in: it prints the page and a one-time code and opens no browser, so the sign-in happens
    /// only in the app's window, which keeps no data in this mode.
    public static func codexLoginSource() -> LoginSource? {
        guard let source = toolSource(.codex).login else { return nil }
        return LoginSource(
            arguments: ["login", "--device-auth"], urlCapture: .deviceCode, needsEnter: false, opensSystemBrowser: false,
            callback: .none, allowedHosts: source.allowedHosts, window: source.window
        )
    }

    /// Notes what a status check found: Connected before any sign-in in this run means the CLI reached a real login.
    func checked(_ target: OnboardingTarget, connected: Bool, duringSignIn: Bool) -> Bool {
        guard connected else { return false }
        if duringSignIn {
            memory.made.withLock { _ = $0.insert(target) }
            return true
        }
        guard memory.made.withLock({ $0.contains(target) }) else {
            memory.fromOutside.withLock { _ = $0.insert(target) }
            return false
        }
        return true
    }

    /// For S3: Codex's sign-in file in the test home gets an invented paid key, so the fix question shows. What the file
    /// already held is kept. Returns the file.
    @discardableResult
    public func addInventedAPIKey() throws -> URL {
        let file = home.appendingPathComponent(".codex/auth.json")
        var settings: [String: Any] = [:]
        if let data = try? Data(contentsOf: file) {
            guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw OnboardingTestError(message: "The test settings could not be read.")
            }
            settings = object
        }
        settings["OPENAI_API_KEY"] = "invented-for-the-onboarding-test"
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try JSONSerialization.data(withJSONObject: settings, options: [.prettyPrinted, .sortedKeys]).write(to: file, options: .atomic)
        return file
    }

    /// Finish in this mode: the connected providers go to the test home's settings file.
    public func saveOnboarding(connected: [AgentProvider]) throws {
        var settings = (try? Data(contentsOf: settingsFile)).flatMap { try? JSONDecoder().decode(AppSettings.self, from: $0) } ?? AppSettings()
        finishOnboarding(settings: &settings, connected: connected)
        try persistAppSettings(settings, at: settingsFile)
    }

    /// Delete test data: removes this run's folder, and only after checking it is inside `onboarding-test`, that no
    /// folder on the way is a link, and that it is the very folder `create` made.
    public func deleteTestData() throws {
        let refused = OnboardingTestError(message: "Only this test run's own folder can be deleted.")
        guard rootIsReal(complete: true), let made = memory.created.withLock({ $0 }) else { throw refused }
        var info = stat()
        guard lstat(home.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              [Int(info.st_dev), Int(info.st_ino)] == made else { throw refused }
        try deleteOnboardingTestRun(home, root: root, racing: racing)
    }

    /// The same, once `stop` has returned: the window's work and the commands it started have ended, so nothing writes
    /// into the run after it is gone.
    public func deleteTestData(after stop: @Sendable () async -> Void) async throws {
        await stop()
        try deleteTestData()
    }
}

/// Removes one run folder. Refused unless `root` is a real folder named `onboarding-test` and `run` is a real folder (not
/// a link) directly inside it, both checked after every link in their path is followed.
public func deleteOnboardingTestRun(_ run: URL, root: URL) throws {
    try deleteOnboardingTestRun(run, root: root, racing: {})
}

func deleteOnboardingTestRun(_ run: URL, root: URL, racing: () -> Void) throws {
    func refuse() -> OnboardingTestError {
        OnboardingTestError(message: "Only a test run inside onboarding-test can be deleted.")
    }
    var rootInfo = stat()
    guard root.standardizedFileURL.lastPathComponent == "onboarding-test",
          lstat(root.path, &rootInfo) == 0, rootInfo.st_mode & S_IFMT == S_IFDIR,
          let realRoot = canonicalPath(root.path), (realRoot as NSString).lastPathComponent == "onboarding-test" else { throw refuse() }
    let name = run.standardizedFileURL.lastPathComponent
    guard !name.isEmpty, name != ".", name != "..", name != "onboarding-test",
          run.standardizedFileURL.deletingLastPathComponent().path == root.standardizedFileURL.path else { throw refuse() }
    var info = stat()
    guard lstat(run.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
          let realRun = canonicalPath(run.path), (realRun as NSString).deletingLastPathComponent == realRoot,
          realRun != realRoot else { throw refuse() }
    racing()
    try FileManager.default.removeItem(atPath: realRun)
}

/// The scenarios of the feature, tried one by one in test mode.
public enum OnboardingTestScenario: String, CaseIterable, Sendable {
    case s1 = "S1", s2 = "S2", s3 = "S3", s4 = "S4", s5 = "S5"
}

public enum OnboardingTestResult: String, Sendable {
    case passed = "Passed"
    case failed = "Failed"
}

/// What Copy result puts on the clipboard, in plain English: the commit, the five results and the last message, with any
/// e-mail, one-time code, token or link query taken out.
public func onboardingTestReport(commit: String?, results: [OnboardingTestScenario: OnboardingTestResult], lastMessage: String?) -> String {
    // The build's commit, whole, when it is one; nothing else is shown in its place.
    let sha = commit.flatMap { $0.range(of: "^[0-9a-f]{7,40}$", options: .regularExpression) != nil ? $0 : nil }
    var lines = ["Cherry Flow onboarding test", "Commit: \(sha ?? "unknown")"]
    for scenario in OnboardingTestScenario.allCases {
        lines.append("\(scenario.rawValue): \(results[scenario]?.rawValue ?? "Not run")")
    }
    lines.append("Last message: \(lastMessage.map(redactedForReport) ?? "none")")
    return lines.joined(separator: "\n")
}

/// The last message the window showed, for Copy result: what a provider ended on, and never a step in between.
public struct OnboardingTestMessages: Sendable {
    public private(set) var last: String?

    public init() {}

    public mutating func record(_ state: OnboardingState, for target: OnboardingTarget) {
        let text: String
        switch state {
        case .connected: text = coreText("Connected", table: "Onboarding")
        case .needsFix: text = coreText("Needs a quick fix", table: "Onboarding")
        case .notAvailableInTestMode: text = coreText("Not available in test mode", table: "Onboarding")
        case .problem(let problem): text = problem.message
        default: return
        }
        last = "\(target.provider?.displayName ?? "GitHub"): \(text)"
    }
}

/// `text` with e-mails, one-time codes, links' queries and anything that looks like a token replaced by `[removed]`.
public func redactedForReport(_ text: String) -> String {
    let patterns = [
        #"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}"#,
        #"(?<![A-Za-z0-9])[A-Z0-9]{4}-[A-Z0-9]{4}(?![A-Za-z0-9])"#,
        #"\?[^\s]*"#,
        #"(?<![A-Za-z0-9])(?=[A-Za-z0-9_\-]*[0-9])(?=[A-Za-z0-9_\-]*[A-Za-z])[A-Za-z0-9_\-]{20,}"#,
    ]
    var result = text
    for pattern in patterns {
        result = result.replacingOccurrences(of: pattern, with: "[removed]", options: .regularExpression)
    }
    return result.replacingOccurrences(of: "\n", with: " ")
}

/// What the test mode's onboarding runs on. The app uses `.live`; tests pass fakes.
struct OnboardingTestPieces: Sendable {
    var agentRunner: @Sendable (AgentProvider, [String: String]) -> any CommandRunner
    var runner: @Sendable ([String: String]) -> any CommandRunner
    var downloader: any ToolDownloader
    var connectivity: any ConnectivityProbe
    /// Starts a sign-in command in the given folder.
    var loginProcess: @Sendable (_ directory: URL) -> any LoginProcess
    var clock: GitHubSetupClock
    var pause: @Sendable (Duration) async -> Void
    var arch: String
}

#if os(macOS) || os(Linux)
extension OnboardingTestPieces {
    static var live: Self {
        Self(
            agentRunner: { provider, environment in OnboardingCommandRunner(provider: provider, environment: environment) },
            runner: { ProcessRunner(environment: $0) },
            downloader: URLSessionToolDownloader(),
            connectivity: liveConnectivity(),
            loginProcess: { LiveLoginProcess(directory: $0) },
            clock: .live,
            pause: { try? await Task.sleep(for: $0) },
            arch: machineArchitecture()
        )
    }

    private static func liveConnectivity() -> any ConnectivityProbe {
        #if canImport(Network)
        NetworkConnectivityProbe()
        #else
        AssumeOnlineForTest()
        #endif
    }
}

private struct AssumeOnlineForTest: ConnectivityProbe {
    func isOnline() async -> Bool { true }
}

extension OnboardingTestMode {
    /// The app's `Onboarding` with every part pointed at the test home: `AgentSetup`, `GitHubSetup`, the status checks,
    /// `configIssues`, `backupAndFix`, the sign-ins and the tools search. `base` is the app's own environment.
    func onboarding(pieces: OnboardingTestPieces, base: [String: String]) -> Onboarding {
        let mode = self
        let home = home
        let environment = environment(base: base)
        let roots = toolRoots
        let locate: @Sendable (AgentProvider) -> String? = { ToolPaths.locate($0.binary, in: roots) }
        let runner: @Sendable (AgentProvider) -> any CommandRunner = { pieces.agentRunner($0, environment) }
        let setup = AgentSetup(
            runner: { pieces.runner($0) }, downloader: pieces.downloader, locate: locate, home: home, arch: pieces.arch,
            environment: environment, temporary: temporary
        )
        let ghEnvironment = ToolPaths(roots: roots).childEnvironment(environment)
        let gitHubSetup = GitHubSetup(
            home: home.path, roots: roots, runner: pieces.runner(ghEnvironment), downloader: pieces.downloader,
            clock: pieces.clock, arch: pieces.arch, log: logLoginLine, environment: environment, installsAppleTools: false
        )
        let scratch = temporary
        let ghSource = GitHubOnboarding.loginSource(insecureStorage: true)
        let codexSource = Self.codexLoginSource()
        let github = GitHubOnboarding(
            setup: gitHubSetup,
            loggedIn: { mode.checked(.github, connected: GitHubOnboarding.readLoggedIn(gitHubSetup), duringSignIn: false) },
            login: { gh in
                Onboarding.captureLogin(
                    .github, cli: gh, process: pieces.loginProcess(home), environment: ghEnvironment, pause: pieces.pause,
                    source: { _ in ghSource }, scratch: scratch
                ) { _ in
                    mode.checked(.github, connected: GitHubOnboarding.readLoggedIn(gitHubSetup), duringSignIn: true) ? .connected : .signedOut
                }
            }
        )
        /// A status check outside a sign-in: Connected from a sign-in this run never made counts as signed out, and the
        /// provider stops being offered.
        let status: @Sendable (AgentProvider, String) -> AgentLoginState = { provider, cli in
            let state = readLoginState(provider, cli: cli, runner: runner(provider), home: home)
            guard state == .connected else { return state }
            return mode.checked(.agent(provider), connected: true, duringSignIn: false) ? .connected : .signedOut
        }
        return Onboarding(
            runner: runner,
            locate: locate,
            connectivity: pieces.connectivity,
            setup: { provider, progress in await setup.ensureReady(provider, progress: progress) },
            status: status,
            issues: { provider, login in configIssues(provider, home: home, login: login) },
            fix: { issues in
                guard let provider = issues.first?.provider else { return }
                try backupAndFix(issues, home: home, runner: runner(provider), locate: locate)
            },
            login: { provider, cli in
                Onboarding.captureLogin(
                    .agent(provider), cli: cli, process: pieces.loginProcess(home), environment: environment, pause: pieces.pause,
                    source: { tool in tool == .codex ? codexSource : toolSource(tool).login }, scratch: scratch
                ) { _ in
                    let state = readLoginState(provider, cli: cli, runner: runner(provider), home: home)
                    _ = mode.checked(.agent(provider), connected: state == .connected, duringSignIn: true)
                    return state
                }
            },
            github: github,
            home: home,
            available: { target in
                guard mode.available(target) else { return false }
                // GitHub only with the Mac's own git: Apple's installer would change the Mac outside the test home.
                return target != .github
                    || GitHubSetup.readyGit(tools: gitHubSetup.tools, runner: gitHubSetup.runner, in: gitHubSetup.workDir) != nil
            }
        )
    }
}
#endif
