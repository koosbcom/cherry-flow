import Foundation
import Synchronization

// CF-650: `--onboarding-test` opens only the Provider setup, on a new and empty test home in
// `~/Library/Caches/Cherry Flow/onboarding-test/<run>`, so S1 to S5 can be tried on the person's own Mac account as if
// the Mac were new, without touching their real settings.
//
// Where each CLI keeps its sign-in in this mode (measured by item name only, never by value):
// - Codex: its own file option, `cli_auth_credentials_store = "file"`, written into the test home's `config.toml`.
// - gh: its own file option, `gh auth login --insecure-storage`: the login goes to `hosts.yml` in the test home.
// - Claude Code: no file option; its Keychain item is named after `CLAUDE_CONFIG_DIR`, which points inside the test home,
//   so it gets an item of its own. If a CLI still finds a sign-in the test home never made, the provider is not offered.
// - Antigravity: keeps its sign-in in the system's credential store with no file option, so it is not offered.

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
    private let memory = SignIns()

    /// Sign-ins made in this run, and the targets whose CLI found one the test home never made.
    private final class SignIns: Sendable {
        let made = Mutex<Set<OnboardingTarget>>([])
        let fromOutside = Mutex<Set<OnboardingTarget>>([])
    }

    public init(realHome: URL = defaultHome, run: String) {
        root = realHome.appendingPathComponent("Library/Caches/Cherry Flow/onboarding-test", isDirectory: true)
        home = root.appendingPathComponent(run, isDirectory: true)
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
        try files.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard mkdir(home.path, 0o700) == 0 else {
            throw OnboardingTestError(message: "The test home could not be made: \(String(cString: strerror(errno)))")
        }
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
        target != .agent(.antigravity) && !memory.fromOutside.withLock { $0.contains(target) }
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

    /// For S3: Claude Code's settings in the test home get an invented paid key, so the fix question shows. Other
    /// settings there are kept. Returns the settings file.
    @discardableResult
    public func addInventedAPIKey() throws -> URL {
        let file = home.appendingPathComponent(".claude/settings.json")
        var settings: [String: Any] = [:]
        if let data = try? Data(contentsOf: file) {
            guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw OnboardingTestError(message: "The test settings could not be read.")
            }
            settings = object
        }
        var env = settings["env"] as? [String: Any] ?? [:]
        env["ANTHROPIC_API_KEY"] = "invented-for-the-onboarding-test"
        settings["env"] = env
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

    /// Delete test data: removes this run's folder, and only after checking it is inside `onboarding-test`.
    public func deleteTestData() throws {
        try deleteOnboardingTestRun(home, root: root)
    }
}

/// Removes one run folder. Refused unless `root` is a real folder named `onboarding-test` and `run` is a real folder (not
/// a link) directly inside it, both checked after every link in their path is followed.
public func deleteOnboardingTestRun(_ run: URL, root: URL) throws {
    func refuse() -> OnboardingTestError {
        OnboardingTestError(message: "Only a test run inside onboarding-test can be deleted.")
    }
    guard root.standardizedFileURL.lastPathComponent == "onboarding-test",
          let realRoot = canonicalPath(root.path), (realRoot as NSString).lastPathComponent == "onboarding-test" else { throw refuse() }
    let name = run.standardizedFileURL.lastPathComponent
    guard !name.isEmpty, name != ".", name != "..", name != "onboarding-test",
          run.standardizedFileURL.deletingLastPathComponent().path == root.standardizedFileURL.path else { throw refuse() }
    var info = stat()
    guard lstat(run.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
          let realRun = canonicalPath(run.path), (realRun as NSString).deletingLastPathComponent == realRoot,
          realRun != realRoot else { throw refuse() }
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
    var lines = ["Cherry Flow onboarding test", "Commit: \(commit.map(redactedForReport) ?? "unknown")"]
    for scenario in OnboardingTestScenario.allCases {
        lines.append("\(scenario.rawValue): \(results[scenario]?.rawValue ?? "Not run")")
    }
    lines.append("Last message: \(lastMessage.map(redactedForReport) ?? "none")")
    return lines.joined(separator: "\n")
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
    var loginProcess: @Sendable () -> any LoginProcess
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
            loginProcess: { LiveLoginProcess() },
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
            clock: pieces.clock, arch: pieces.arch, log: logLoginLine, environment: environment
        )
        let scratch = temporary
        let ghSource = GitHubOnboarding.loginSource(insecureStorage: true)
        let github = GitHubOnboarding(
            setup: gitHubSetup,
            loggedIn: { mode.checked(.github, connected: GitHubOnboarding.readLoggedIn(gitHubSetup), duringSignIn: false) },
            login: { gh in
                Onboarding.captureLogin(
                    .github, cli: gh, process: pieces.loginProcess(), environment: ghEnvironment, pause: pieces.pause,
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
                    provider, cli: cli, process: pieces.loginProcess(), environment: environment, pause: pieces.pause, scratch: scratch
                ) { _ in
                    let state = readLoginState(provider, cli: cli, runner: runner(provider), home: home)
                    _ = mode.checked(.agent(provider), connected: state == .connected, duringSignIn: true)
                    return state
                }
            },
            github: github,
            home: home,
            available: { mode.available($0) }
        )
    }
}
#endif
