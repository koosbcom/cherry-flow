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

    /// Sign-ins made in this run, the targets whose CLI found one the test home never made, the folders made (device and
    /// inode of `root`, then of the run), and every sign-in started, which Delete test data waits for.
    private final class SignIns: Sendable {
        let made = Mutex<Set<OnboardingTarget>>([])
        let fromOutside = Mutex<Set<OnboardingTarget>>([])
        let created = Mutex<[Int]?>(nil)
        let sessions = Mutex<[LoginSession]>([])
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

    /// Opens `root`, one folder at a time from the person's home without following a link; with `making`, the folders
    /// missing on the way are made. Nil when one is a link or not a folder: the test home would end up somewhere else.
    private func openRoot(making: Bool) -> OpenFolder? {
        guard var folder = OpenFolder(path: realHome.path) else { return nil }
        for name in Self.rootPath {
            if making { _ = mkdirat(folder.fd, name, 0o700) }
            guard let next = OpenFolder(in: folder, name) else { return nil }
            folder = next
        }
        return folder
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
        // Everything is made inside folders already open, never by path again: a link put anywhere on the way, even after
        // the checks, cannot send the test home, and later Delete test data, somewhere else.
        guard let rootFolder = openRoot(making: true) else { throw OnboardingTestError(message: "The test folder leads somewhere else.") }
        racing()
        let run = home.lastPathComponent
        guard mkdirat(rootFolder.fd, run, 0o700) == 0 else {
            throw OnboardingTestError(message: "The test home could not be made: \(String(cString: strerror(errno)))")
        }
        guard let runFolder = OpenFolder(in: rootFolder, run), let rootID = rootFolder.identity, let runID = runFolder.identity else {
            throw OnboardingTestError(message: "The test home could not be made.")
        }
        memory.created.withLock { $0 = rootID + runID }
        for name in ["tmp", ".config", ".codex"] where mkdirat(runFolder.fd, name, 0o700) != 0 {
            throw OnboardingTestError(message: "The test home could not be made: \(String(cString: strerror(errno)))")
        }
        // Codex's own option to keep its sign-in in a file, never the Keychain.
        let config = "cli_auth_credentials_store = \"file\"\nmcp_oauth_credentials_store = \"file\"\n"
        guard let codex = OpenFolder(in: runFolder, ".codex"), codex.writeNew(Data(config.utf8), named: "config.toml") else {
            throw OnboardingTestError(message: "The test home could not be made.")
        }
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

    /// Delete test data: removes this run's folder, and only after checking that no folder on the way is a link and
    /// that `onboarding-test` and the run are the very folders `create` made. The removal then works inside the folders
    /// it opened and checked, never by path, so a link put there afterwards changes nothing.
    public func deleteTestData() throws {
        let refused = OnboardingTestError(message: "Only this test run's own folder can be deleted.")
        let run = home.lastPathComponent
        guard let made = memory.created.withLock({ $0 }), let rootFolder = openRoot(making: false), rootFolder.identity == Array(made.prefix(2)),
              let runFolder = OpenFolder(in: rootFolder, run), runFolder.identity == Array(made.suffix(2)) else { throw refused }
        racing()
        try rootFolder.remove(runFolder, named: run)
    }

    /// The same, once `stop` has returned and every sign-in this run started has ended, its command and status checks
    /// included: nothing writes into the run after it is gone.
    public func deleteTestData(after stop: @Sendable () async -> Void) async throws {
        await stop()
        for session in memory.sessions.withLock({ $0 }) {
            session.cancel()
            await session.ended()
        }
        try deleteTestData()
    }

    /// Keeps a sign-in this run started, so Delete test data can wait for it.
    func tracked(_ session: LoginSession) -> LoginSession {
        memory.sessions.withLock { $0.append(session) }
        return session
    }

    /// How many sign-ins this run started.
    var signInsStarted: Int { memory.sessions.withLock { $0.count } }
}

/// Removes one run folder. Refused unless `root` is a folder named `onboarding-test`, not a link itself, and `run` is a
/// folder (not a link) directly inside it. The removal works inside the folders it opened, never by path.
public func deleteOnboardingTestRun(_ run: URL, root: URL) throws {
    let refused = OnboardingTestError(message: "Only a test run inside onboarding-test can be deleted.")
    let name = run.standardizedFileURL.lastPathComponent
    guard root.standardizedFileURL.lastPathComponent == "onboarding-test",
          !name.isEmpty, name != ".", name != "..", name != "onboarding-test",
          run.standardizedFileURL.deletingLastPathComponent().path == root.standardizedFileURL.path,
          let rootFolder = OpenFolder(path: root.path, followsLink: false), let runFolder = OpenFolder(in: rootFolder, name) else { throw refused }
    try rootFolder.remove(runFolder, named: name)
}

/// A folder kept open while it is worked in, so a link put in its place later changes nothing. Closed when released.
final class OpenFolder {
    let fd: Int32

    /// `path` itself; its last step must not be a link unless `followsLink`.
    init?(path: String, followsLink: Bool = true) {
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | (followsLink ? 0 : O_NOFOLLOW))
        guard fd >= 0 else { return nil }
        self.fd = fd
    }

    /// The folder `name` inside `parent`; nil when it is a link or not a folder.
    init?(in parent: OpenFolder, _ name: String) {
        let fd = openat(parent.fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        self.fd = fd
    }

    deinit { close(fd) }

    /// Device and inode.
    var identity: [Int]? {
        var info = stat()
        guard fstat(fd, &info) == 0 else { return nil }
        return [Int(info.st_dev), Int(info.st_ino)]
    }

    /// Writes a new file only this user can read; false when it exists already or cannot be written.
    func writeNew(_ data: Data, named name: String) -> Bool {
        let file = openat(fd, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard file >= 0 else { return false }
        defer { close(file) }
        return data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let written = write(file, bytes.baseAddress! + offset, bytes.count - offset)
                guard written > 0 else { return false }
                offset += written
            }
            return true
        }
    }

    /// Removes `child`, open and already checked, which was found here under `name`. The name is looked up only once more,
    /// to move what it holds to a name only this call knows; that is removed only when it is `child` itself. A folder put
    /// under `name` after the checks is moved back and left alone, and the removal is refused.
    func remove(_ child: OpenFolder, named name: String) throws {
        let refused = OnboardingTestError(message: "Only this test run's own folder can be deleted.")
        guard let identity = child.identity else { throw refused }
        let away = ".deleting-" + UUID().uuidString
        guard renameat(fd, name, fd, away) == 0 else { throw refused }
        var moved = stat()
        guard fstatat(fd, away, &moved, AT_SYMLINK_NOFOLLOW) == 0, [Int(moved.st_dev), Int(moved.st_ino)] == identity else {
            // Not the checked folder: it goes back under its name, unless something took the name meanwhile.
            var taken = stat()
            if fstatat(fd, name, &taken, AT_SYMLINK_NOFOLLOW) != 0 && errno == ENOENT { _ = renameat(fd, away, fd, name) }
            throw refused
        }
        try child.removeContents()
        guard unlinkat(fd, away, AT_REMOVEDIR) == 0 else {
            throw OnboardingTestError(message: "The test data could not be deleted: \(String(cString: strerror(errno)))")
        }
    }

    /// Removes everything inside, a folder at a time; links are removed, never followed.
    func removeContents() throws {
        let failed = { OnboardingTestError(message: "The test data could not be deleted: \(String(cString: strerror(errno)))") }
        let copy = dup(fd)
        guard copy >= 0 else { throw failed() }
        guard let listing = fdopendir(copy) else {
            close(copy)
            throw failed()
        }
        var names: [String] = []
        while let entry = readdir(listing) {
            let name = withUnsafeBytes(of: entry.pointee.d_name) { raw in
                String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
            }
            if name != "." && name != ".." { names.append(name) }
        }
        closedir(listing)
        for name in names {
            var info = stat()
            guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                if errno == ENOENT { continue }
                throw failed()
            }
            if info.st_mode & S_IFMT == S_IFDIR {
                guard let folder = OpenFolder(in: self, name) else { throw failed() }
                try folder.removeContents()
                guard unlinkat(fd, name, AT_REMOVEDIR) == 0 || errno == ENOENT else { throw failed() }
            } else {
                guard unlinkat(fd, name, 0) == 0 || errno == ENOENT else { throw failed() }
            }
        }
    }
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
                mode.tracked(Onboarding.captureLogin(
                    .github, cli: gh, process: pieces.loginProcess(home), environment: ghEnvironment, pause: pieces.pause,
                    source: { _ in ghSource }, scratch: scratch
                ) { _ in
                    mode.checked(.github, connected: GitHubOnboarding.readLoggedIn(gitHubSetup), duringSignIn: true) ? .connected : .signedOut
                })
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
                mode.tracked(Onboarding.captureLogin(
                    .agent(provider), cli: cli, process: pieces.loginProcess(home), environment: environment, pause: pieces.pause,
                    source: { tool in tool == .codex ? codexSource : toolSource(tool).login }, scratch: scratch
                ) { _ in
                    let state = readLoginState(provider, cli: cli, runner: runner(provider), home: home)
                    _ = mode.checked(.agent(provider), connected: state == .connected, duringSignIn: true)
                    return state
                })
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
