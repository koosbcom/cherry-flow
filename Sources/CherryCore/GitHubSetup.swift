import Foundation

// CF-576: clicking GitHub leaves git and gh ready with no Homebrew and no Terminal, then points git at the gh login.
// git comes from Apple's Command Line Tools (Apple's own window); gh from its official release, into `tools/bin/gh`.

/// What the GitHub setup is doing, for the UI.
public enum GitHubSetupProgress: Equatable, Sendable {
    /// Apple's window to install the Command Line Tools is open; the app waits for the person to finish it.
    case waitingForAppleTools
    case installingGH
}

/// Time for the wait on Apple's tools; tests pass a fake that moves forward on every sleep.
public struct GitHubSetupClock: Sendable {
    public let now: @Sendable () -> TimeInterval
    public let sleep: @Sendable (TimeInterval) async throws -> Void

    public init(now: @escaping @Sendable () -> TimeInterval, sleep: @escaping @Sendable (TimeInterval) async throws -> Void) {
        self.now = now
        self.sleep = sleep
    }

    public static let live = Self(now: { ProcessInfo.processInfo.systemUptime }, sleep: { try await Task.sleep(for: .seconds($0)) })
}

public struct GitHubSetup: Sendable {
    /// The oldest gh the app keeps; anything older is replaced by the official release.
    public static let minimumGHVersion = [2, 40, 0]
    /// How often `xcode-select -p` is asked while Apple's window is open, and for how long at most.
    public static let appleToolsPollInterval: TimeInterval = 10
    public static let appleToolsTimeout: TimeInterval = 45 * 60

    static let xcodeSelect = "/usr/bin/xcode-select"
    static let systemGit = "/usr/bin/git"

    public let home: String
    /// Where git and gh are looked for: `toolSearchRoots`, the app's tools folder first. Tests pass their own.
    public let roots: [String]
    public let runner: any CommandRunner
    public let downloader: any ToolDownloader
    public let clock: GitHubSetupClock
    public let arch: String
    /// Fixed English lines naming outcomes only, never command output.
    public let log: @Sendable (String) -> Void

    public init(
        home: String = NSHomeDirectory(), path: String = "", roots: [String]? = nil, runner: (any CommandRunner)? = nil,
        downloader: (any ToolDownloader)? = nil, clock: GitHubSetupClock = .live, arch: String = machineArchitecture(),
        log: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        self.home = home
        let roots = roots ?? toolSearchRoots(home: home, path: path, includeNpmGlobal: false)
        self.roots = roots
        self.runner = runner ?? ProcessRunner(environment: ToolPaths(roots: roots).childEnvironment())
        self.downloader = downloader ?? URLSessionToolDownloader()
        self.clock = clock
        self.arch = arch
        self.log = log
    }

    var tools: ToolPaths { ToolPaths(roots: roots) }
    var workDir: URL { URL(fileURLWithPath: home, isDirectory: true) }

    /// True when a git outside `/usr/bin` answers `--version`, or when the Command Line Tools are installed
    /// (`xcode-select -p` exits 0) and `/usr/bin/git --version` then exits 0. `/usr/bin/git` is only a shortcut:
    /// run without the tools it opens Apple's window, so it never runs before `xcode-select -p` says they are there.
    public static func gitReady(tools: ToolPaths, runner: any CommandRunner) -> Bool {
        let dir = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        if let git = tools.git, (git as NSString).deletingLastPathComponent != "/usr/bin",
           runner.run([git, "--version"], in: dir).status == 0 {
            return true
        }
        return appleToolsReady(runner: runner, in: dir)
    }

    static func appleToolsReady(runner: any CommandRunner, in dir: URL) -> Bool {
        guard runner.run([xcodeSelect, "-p"], in: dir).status == 0 else { return false }
        return runner.run([systemGit, "--version"], in: dir).status == 0
    }

    /// Leaves a working git: asks Apple's window to install the Command Line Tools when needed, then waits for them,
    /// checking every 10 s for up to 45 minutes.
    public func ensureGit(progress: @Sendable (GitHubSetupProgress) -> Void = { _ in }) async -> Result<Void, OnboardingProblem> {
        if Self.gitReady(tools: tools, runner: runner) { return .success(()) }
        let install = runner.run([Self.xcodeSelect, "--install"], in: workDir)
        if (install.out + install.err).localizedCaseInsensitiveContains("already installed") {
            log("github setup: apple tools already installed")
            return .success(())
        }
        log("github setup: apple tools install requested")
        progress(.waitingForAppleTools)
        let start = clock.now()
        while clock.now() - start < Self.appleToolsTimeout {
            do { try await clock.sleep(Self.appleToolsPollInterval) } catch { break }
            if Self.appleToolsReady(runner: runner, in: workDir) {
                log("github setup: apple tools ready")
                return .success(())
            }
        }
        log(OnboardingProblem.appleToolsNotInstalled.logLine)
        return .failure(.appleToolsNotInstalled)
    }

    /// Leaves a gh at or above `minimumGHVersion`, installing the official release into `tools/bin/gh` when gh is
    /// missing, its version can't be read, or it is too old. Returns gh's path.
    public func ensureGH(progress: @Sendable (GitHubSetupProgress) -> Void = { _ in }) async -> Result<String, OnboardingProblem> {
        if let gh = tools.gh {
            let result = runner.run([gh, "--version"], in: workDir)
            if result.status == 0, let version = Self.ghVersion(result.out), Self.atLeastMinimum(version) {
                return .success(gh)
            }
            log("github setup: gh missing or too old, installing")
        } else {
            log("github setup: gh not found, installing")
        }
        progress(.installingGH)
        return await installRelease(.gh, arch: arch, home: workDir, downloader: downloader, runner: runner, log: log)
    }

    /// The version in `gh --version` output (`gh version 2.63.2 (2024-12-05)`), or nil.
    public static func ghVersion(_ output: String) -> [Int]? {
        guard let match = output.firstMatch(of: /gh version (\d+)\.(\d+)\.(\d+)/) else { return nil }
        let parts = [match.1, match.2, match.3].compactMap { Int($0) }
        return parts.count == 3 ? parts : nil
    }

    static func atLeastMinimum(_ version: [Int]) -> Bool {
        !version.lexicographicallyPrecedes(minimumGHVersion)
    }

    /// Points git at the gh login (`gh auth setup-git`). Only the exit code is logged: gh's output can name the account or a token.
    /// Without a runner, gh runs with `tools.childEnvironment()`.
    public static func finishGitHubLogin(
        tools: ToolPaths, runner: (any CommandRunner)? = nil, log: @Sendable (String) -> Void = { _ in }
    ) -> Result<Void, OnboardingProblem> {
        guard let gh = tools.gh else {
            log("gh auth setup-git: gh not found")
            return .failure(.loginFailed)
        }
        let runner = runner ?? ProcessRunner(environment: tools.childEnvironment())
        let result = runner.run([gh, "auth", "setup-git", "--hostname", "github.com"], in: URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true))
        guard result.status == 0 else {
            log("gh auth setup-git: failed (exit \(result.status))")
            return .failure(.loginFailed)
        }
        log("gh auth setup-git: done")
        return .success(())
    }

    /// The same, with this setup's folders, runner and log.
    public func finishGitHubLogin() -> Result<Void, OnboardingProblem> {
        Self.finishGitHubLogin(tools: tools, runner: runner, log: log)
    }
}
