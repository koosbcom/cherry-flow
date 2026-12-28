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

/// The fixed lines the GitHub setup logs, in English. They name outcomes only, never command output.
public enum GitHubSetupLog: String, CaseIterable, Sendable {
    case appleToolsAlreadyInstalled = "github setup: apple tools already installed"
    case appleToolsRequested = "github setup: apple tools install requested"
    case appleToolsReady = "github setup: apple tools ready"
    case ghOutdated = "github setup: gh missing or too old, installing"
    case ghNotFound = "github setup: gh not found, installing"
    case setupGitNoGH = "gh auth setup-git: gh not found"
    case setupGitNoGit = "gh auth setup-git: git not ready"
    case setupGitFailed = "gh auth setup-git: failed (exit %lld)"
    case setupGitDone = "gh auth setup-git: done"

    /// The line with the exit code in place of `%lld`.
    public func line(exit: Int32? = nil) -> String {
        rawValue.replacingOccurrences(of: "%lld", with: exit.map(String.init) ?? "")
    }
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
    /// What git and gh run with, before `ToolPaths.childEnvironment` sets their PATH: the app's own by default.
    public let environment: [String: String]
    /// False in `--onboarding-test`: Apple's installer changes the Mac outside the test home, so it is never asked for.
    public let installsAppleTools: Bool

    public init(
        home: String = NSHomeDirectory(), path: String = "", roots: [String]? = nil, runner: (any CommandRunner)? = nil,
        downloader: (any ToolDownloader)? = nil, clock: GitHubSetupClock = .live, arch: String = machineArchitecture(),
        log: @escaping @Sendable (String) -> Void = { _ in },
        environment: [String: String] = ProcessInfo.processInfo.environment,
        installsAppleTools: Bool = true
    ) {
        self.home = home
        let roots = roots ?? toolSearchRoots(home: home, path: path, includeNpmGlobal: false)
        self.roots = roots
        self.environment = environment
        self.installsAppleTools = installsAppleTools
        self.runner = runner ?? ProcessRunner(environment: ToolPaths(roots: roots).childEnvironment(environment))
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
        readyGit(tools: tools, runner: runner, in: URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)) != nil
    }

    /// The git that answered: the first git in the roots when it is not Apple's shortcut (a link to it counts as the
    /// shortcut) and runs, else `/usr/bin/git` once the Command Line Tools are there. Nil when neither works.
    static func readyGit(tools: ToolPaths, runner: any CommandRunner, in dir: URL) -> String? {
        if let git = tools.git, !isSystemGit(git), runner.run([git, "--version"], in: dir).status == 0 {
            return git
        }
        return appleToolsReady(runner: runner, in: dir) ? systemGit : nil
    }

    /// True for anything in `/usr/bin`, or that leads there through links, even when the link's target is missing; and
    /// for any path that is the same folder or the same file as `/usr/bin/git` on disk (another spelling, a hard link).
    static func isSystemGit(_ path: String) -> Bool {
        var current = (path as NSString).standardizingPath
        for _ in 0..<40 {
            if (current as NSString).deletingLastPathComponent == "/usr/bin" { return true }
            guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: current) else { break }
            current = target.hasPrefix("/") ? target : ((current as NSString).deletingLastPathComponent as NSString).appendingPathComponent(target)
            current = (current as NSString).standardizingPath
        }
        // A linked folder on the way (`/opt/x` → `/usr/bin`) shows once the whole path is resolved.
        let resolved = URL(fileURLWithPath: current).resolvingSymlinksInPath().path
        let folder = (resolved as NSString).deletingLastPathComponent
        if folder == "/usr/bin" { return true }
        if let id = fileIdentity(folder), id == fileIdentity("/usr/bin") { return true }
        if let id = fileIdentity(resolved), id == fileIdentity(systemGit) { return true }
        return false
    }

    /// The device and inode of the item at `path`, following links; nil when it can't be read.
    static func fileIdentity(_ path: String) -> [Int]? {
        var info = stat()
        guard stat(path, &info) == 0 else { return nil }
        return [Int(info.st_dev), Int(info.st_ino)]
    }

    static func appleToolsReady(runner: any CommandRunner, in dir: URL) -> Bool {
        guard runner.run([xcodeSelect, "-p"], in: dir).status == 0 else { return false }
        return runner.run([systemGit, "--version"], in: dir).status == 0
    }

    /// Leaves a working git: asks Apple's window to install the Command Line Tools when needed, then waits for them,
    /// checking every 10 s for up to 45 minutes. A check that would land past the deadline never counts.
    public func ensureGit(progress: @Sendable (GitHubSetupProgress) -> Void = { _ in }) async -> Result<Void, OnboardingProblem> {
        if Self.readyGit(tools: tools, runner: runner, in: workDir) != nil { return .success(()) }
        guard installsAppleTools else { return .failure(.appleToolsNotInstalled) }
        let install = runner.run([Self.xcodeSelect, "--install"], in: workDir)
        if (install.out + install.err).localizedCaseInsensitiveContains("already installed") {
            log(GitHubSetupLog.appleToolsAlreadyInstalled.line())
            return .success(())
        }
        log(GitHubSetupLog.appleToolsRequested.line())
        progress(.waitingForAppleTools)
        let deadline = clock.now() + Self.appleToolsTimeout
        while true {
            let remaining = deadline - clock.now()
            guard remaining > 0 else { break }
            do { try await clock.sleep(min(Self.appleToolsPollInterval, remaining)) } catch { break }
            guard clock.now() <= deadline else { break }
            // The check itself takes time: one that ends past the deadline does not count either.
            if Self.appleToolsReady(runner: runner, in: workDir), clock.now() <= deadline {
                log(GitHubSetupLog.appleToolsReady.line())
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
            log(GitHubSetupLog.ghOutdated.line())
        } else {
            log(GitHubSetupLog.ghNotFound.line())
        }
        progress(.installingGH)
        return await installRelease(.gh, arch: arch, home: workDir, downloader: downloader, runner: runner, log: log)
    }

    /// The version on the `gh version X.Y.Z` line of `gh --version` (`gh version 2.63.2 (2024-12-05)`), or nil when
    /// the line is missing or the version field is anything else (`2.40.0.1`, `2.40.0-rc1`).
    public static func ghVersion(_ output: String) -> [Int]? {
        for line in output.split(whereSeparator: \.isNewline) {
            guard let match = line.wholeMatch(of: /gh version (\d+)\.(\d+)\.(\d+)(?: \(.*\))?\s*/) else { continue }
            let parts = [match.1, match.2, match.3].compactMap { Int($0) }
            return parts.count == 3 ? parts : nil
        }
        return nil
    }

    static func atLeastMinimum(_ version: [Int]) -> Bool {
        !version.lexicographicallyPrecedes(minimumGHVersion)
    }

    /// Points git at the gh login (`gh auth setup-git`). gh finds git through PATH, so the git that passed the
    /// readiness check goes first on it; the working folder is `home`.
    /// A normal login (`home` is the environment's `HOME`) changes nothing else, so git writes where the person's git reads.
    /// With an injected `home`, git's global config is pinned inside it: `HOME`, `GIT_CONFIG_GLOBAL` and
    /// `XDG_CONFIG_HOME` point there and `GIT_CONFIG` is removed, so nothing inherited sends the write elsewhere;
    /// gh keeps reading its login where it was saved (`GH_CONFIG_DIR`, else the inherited `XDG_CONFIG_HOME`, else `home`).
    /// Only the exit code is logged: gh's output can name the account or a token.
    /// Without a runner, gh runs with `tools.childEnvironment()`.
    public static func finishGitHubLogin(
        tools: ToolPaths, runner: (any CommandRunner)? = nil, home: String = NSHomeDirectory(),
        environment: [String: String] = ProcessInfo.processInfo.environment, log: @Sendable (String) -> Void = { _ in }
    ) -> Result<Void, OnboardingProblem> {
        guard let gh = tools.gh else {
            log(GitHubSetupLog.setupGitNoGH.line())
            return .failure(.loginFailed)
        }
        let runner = runner ?? ProcessRunner(environment: tools.childEnvironment())
        let dir = URL(fileURLWithPath: home, isDirectory: true)
        guard let git = readyGit(tools: tools, runner: runner, in: dir) else {
            log(GitHubSetupLog.setupGitNoGit.line())
            return .failure(.loginFailed)
        }
        let path = ([(git as NSString).deletingLastPathComponent] + tools.path.split(separator: ":").map(String.init))
        var seen = Set<String>()
        let pathValue = path.filter { seen.insert($0).inserted }.joined(separator: ":")
        let homeURL = URL(fileURLWithPath: home, isDirectory: true)
        let ghConfig = environment["GH_CONFIG_DIR"].flatMap { $0.isEmpty ? nil : $0 }
            ?? environment["XDG_CONFIG_HOME"].flatMap { $0.isEmpty ? nil : ($0 as NSString).appendingPathComponent("gh") }
            ?? homeURL.appendingPathComponent(".config/gh").path
        let isolated = (home as NSString).standardizingPath != ((environment["HOME"] ?? NSHomeDirectory()) as NSString).standardizingPath
        let setupGit = [gh, "auth", "setup-git", "--hostname", "github.com"]
        let command = isolated ? [
            "/usr/bin/env", "-u", "GIT_CONFIG", "HOME=\(home)", "PATH=\(pathValue)",
            "GIT_CONFIG_GLOBAL=\(homeURL.appendingPathComponent(".gitconfig").path)",
            "XDG_CONFIG_HOME=\(homeURL.appendingPathComponent(".config").path)", "GH_CONFIG_DIR=\(ghConfig)",
        ] + setupGit : ["/usr/bin/env", "PATH=\(pathValue)"] + setupGit
        let result = runner.run(command, in: dir)
        guard result.status == 0 else {
            log(GitHubSetupLog.setupGitFailed.line(exit: result.status))
            return .failure(.loginFailed)
        }
        log(GitHubSetupLog.setupGitDone.line())
        return .success(())
    }

    /// The same, with this setup's folders, home, runner and log.
    public func finishGitHubLogin() -> Result<Void, OnboardingProblem> {
        Self.finishGitHubLogin(tools: tools, runner: runner, home: home, environment: environment, log: log)
    }
}
