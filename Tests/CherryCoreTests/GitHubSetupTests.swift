import Foundation
import Synchronization
import Testing
@testable import CherryCore

private let ghTag = "v2.63.0"
private let ghAsset = "gh_2.63.0_macOS_arm64.zip"
private let ghSums = "gh_2.63.0_checksums.txt"
private let ghBinary = "gh_2.63.0_macOS_arm64/bin/gh"
private let ghSum = String(repeating: "c", count: 64)

/// Serves an invented gh release from memory: no network.
private struct FakeGHDownloader: ToolDownloader {
    func data(_ url: URL) async throws -> Data {
        #expect(url.absoluteString == "https://api.github.com/repos/cli/cli/releases/latest")
        let assets = [ghAsset, ghSums].map { ["name": $0, "browser_download_url": "https://example.invalid/\($0)"] }
        return try JSONSerialization.data(withJSONObject: ["tag_name": ghTag, "assets": assets])
    }

    func file(_ url: URL, to: URL) async throws {
        let body = url.lastPathComponent == ghSums ? "\(ghSum)  \(ghAsset)\n" : "zip bytes"
        try Data(body.utf8).write(to: to)
    }
}

/// Records every command. `answer` decides first; then the release checks and extraction are faked,
/// and chmod, cp, mv and rm run for real inside the temporary home.
private final class FakeRunner: CommandRunner, Sendable {
    let answer: @Sendable ([String]) -> CommandResult?
    private let recorded = Mutex<[([String], URL)]>([])
    var commands: [[String]] { recorded.withLock { $0.map(\.0) } }
    var dirs: [URL] { recorded.withLock { $0.map(\.1) } }

    init(answer: @escaping @Sendable ([String]) -> CommandResult? = { _ in nil }) { self.answer = answer }

    func run(_ args: [String], in dir: URL) -> CommandResult {
        recorded.withLock { $0.append((args, dir)) }
        if let result = answer(args) { return result }
        let ok = CommandResult(status: 0, out: "", err: "")
        switch args.first {
        case "/usr/bin/shasum": return CommandResult(status: 0, out: "\(ghSum)  \(args.last!)\n", err: "")
        case "/usr/bin/zipinfo": return CommandResult(status: 0, out: "gh_2.63.0_macOS_arm64/\n\(ghBinary)\n", err: "")
        case "/usr/bin/ditto":
            let file = URL(fileURLWithPath: args[args.count - 1]).appendingPathComponent(ghBinary)
            try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? Data("new gh".utf8).write(to: file)
            return ok
        case "/usr/bin/codesign": return ok
        case "/usr/bin/xattr": return CommandResult(status: 1, out: "", err: "")
        default:
            if args.last == "--version" { return CommandResult(status: 0, out: "gh version 2.63.0 (2026-01-01)\n", err: "") }
            // Only file moves inside the temporary home run for real; anything else (xcode-select, gh) never does.
            guard ["/bin/chmod", "/bin/cp", "/bin/mv", "/bin/rm"].contains(args.first ?? "") else { return CommandResult(status: 127, out: "", err: "") }
            return ProcessRunner().run(args, in: dir)
        }
    }

    func ran(_ program: String, _ arguments: String...) -> Int {
        commands.filter { $0.first == program && Array($0.dropFirst()) == arguments }.count
    }
}

/// Moves forward only when the code sleeps.
private final class FakeClock: Sendable {
    private let time = Mutex<TimeInterval>(1000)
    /// Seconds each sleep runs over, as a busy Mac may.
    let overshoot: TimeInterval
    private let slept = Mutex<[TimeInterval]>([])
    init(overshoot: TimeInterval = 0) { self.overshoot = overshoot }
    var now: TimeInterval { time.withLock { $0 } }
    var sleeps: [TimeInterval] { slept.withLock { $0 } }
    /// Time a command takes.
    func advance(_ seconds: TimeInterval) { time.withLock { $0 += seconds } }
    var clock: GitHubSetupClock {
        GitHubSetupClock(now: { [self] in now }, sleep: { [self] seconds in
            slept.withLock { $0.append(seconds) }
            time.withLock { $0 += seconds + overshoot }
        })
    }
}

private final class Lines: Sendable {
    private let stored = Mutex<[String]>([])
    var all: [String] { stored.withLock { $0 } }
    func add(_ line: String) { stored.withLock { $0.append(line) } }
}

private func result(_ status: Int32, _ out: String = "", _ err: String = "") -> CommandResult {
    CommandResult(status: status, out: out, err: err)
}

private func temporaryHome() throws -> URL {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent("github-setup-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    return home
}

/// A folder holding an executable file called `name`, so `ToolPaths` finds it; it never runs.
private func folderWith(_ name: String, in home: URL) throws -> URL {
    let dir = home.appendingPathComponent("fake-bin-\(name)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let file = dir.appendingPathComponent(name)
    try Data("#!/bin/sh\nexit 1\n".utf8).write(to: file)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
    return dir
}

private let xcodeSelect = "/usr/bin/xcode-select"

/// The value an `/usr/bin/env NAME=value …` command sets for `name`.
private func envValue(_ command: [String]?, _ name: String) -> String? {
    command?.first { $0.hasPrefix("\(name)=") }.map { String($0.dropFirst(name.count + 1)) }
}

/// A git that is not Apple's shortcut, for tests that run git for real; nil when this machine has none.
private func realGit() -> String? {
    #if os(macOS)
    let candidates = ["/opt/homebrew/bin/git", "/usr/local/bin/git", "/Library/Developer/CommandLineTools/usr/bin/git",
                      "/Applications/Xcode.app/Contents/Developer/usr/bin/git"]
    #else
    let candidates = ["/usr/bin/git", "/usr/local/bin/git"]
    #endif
    return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
}

@Suite struct GitHubSetupTests {
    @Test("atalho do git não conta") func systemGitShortcutDoesNotCount() {
        let runner = FakeRunner { $0 == [xcodeSelect, "-p"] ? result(2) : nil }
        #expect(!GitHubSetup.gitReady(tools: ToolPaths(roots: ["/usr/bin"]), runner: runner))
        #expect(runner.ran(xcodeSelect, "-p") == 1)
        #expect(!runner.commands.contains { $0.first == "/usr/bin/git" })
    }

    @Test func appleToolsThenSystemGitCount() {
        let runner = FakeRunner { $0 == [xcodeSelect, "-p"] ? result(0, "/Library/Developer/CommandLineTools\n") : nil }
        #expect(GitHubSetup.gitReady(tools: ToolPaths(roots: ["/usr/bin"]), runner: runner))
        #expect(runner.commands == [[xcodeSelect, "-p"], ["/usr/bin/git", "--version"]])
    }

    @Test func gitOutsideUsrBinCountsWithoutAppleTools() throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let dir = try folderWith("git", in: home)
        let git = dir.appendingPathComponent("git").path
        let runner = FakeRunner { $0 == [git, "--version"] ? result(0, "git version 2.50.1\n") : result(2) }
        #expect(GitHubSetup.gitReady(tools: ToolPaths(roots: [dir.path, "/usr/bin"]), runner: runner))
        #expect(runner.commands == [[git, "--version"]])
    }

    @Test func brokenGitOutsideUsrBinFallsBackToAppleTools() throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let dir = try folderWith("git", in: home)
        let runner = FakeRunner { _ in result(1) }
        #expect(!GitHubSetup.gitReady(tools: ToolPaths(roots: [dir.path]), runner: runner))
        #expect(runner.ran(xcodeSelect, "-p") == 1)
        #expect(!runner.commands.contains { $0.first == "/usr/bin/git" })
    }

    @Test("instala as ferramentas da Apple") func installsAppleTools() async throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let probes = Mutex(0)
        let runner = FakeRunner { args in
            if args == [xcodeSelect, "-p"] {
                let count = probes.withLock { $0 += 1; return $0 }
                return count >= 3 ? result(0) : result(2)
            }
            if args == [xcodeSelect, "--install"] { return result(0, "xcode-select: note: install requested for command line developer tools\n") }
            return nil
        }
        let clock = FakeClock(), start = clock.now
        let progress = Mutex<[GitHubSetupProgress]>([])
        let setup = GitHubSetup(home: home.path, roots: [], runner: runner, downloader: FakeGHDownloader(), clock: clock.clock)
        let outcome = await setup.ensureGit { step in progress.withLock { $0.append(step) } }
        #expect((try? outcome.get()) != nil)
        #expect(runner.ran(xcodeSelect, "--install") == 1)
        #expect(runner.ran(xcodeSelect, "-p") == 3)
        #expect(progress.withLock { $0 } == [.waitingForAppleTools])
        #expect(clock.now - start == 20)
        // `/usr/bin/git` only ever runs after `xcode-select -p` exited 0.
        let firstGit = try #require(runner.commands.firstIndex { $0.first == "/usr/bin/git" })
        #expect(runner.commands[..<firstGit].filter { $0 == [xcodeSelect, "-p"] }.count == 3)
    }

    @Test func alreadyInstalledCountsAsReady() async throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let runner = FakeRunner { args in
            if args == [xcodeSelect, "--install"] {
                return result(1, "", "xcode-select: error: command line tools are already installed, use \"Software Update\" in System Settings to install updates\n")
            }
            return args == [xcodeSelect, "-p"] ? result(2) : nil
        }
        let clock = FakeClock(), start = clock.now
        let setup = GitHubSetup(home: home.path, roots: [], runner: runner, downloader: FakeGHDownloader(), clock: clock.clock)
        #expect((try? await setup.ensureGit().get()) != nil)
        #expect(clock.now == start)
    }

    @Test("desiste depois de 45 minutos") func givesUpAfter45Minutes() async throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let runner = FakeRunner { $0.first == xcodeSelect ? result(2) : nil }
        let clock = FakeClock(), start = clock.now
        let lines = Lines()
        let setup = GitHubSetup(
            home: home.path, roots: [], runner: runner, downloader: FakeGHDownloader(), clock: clock.clock, log: { lines.add($0) }
        )
        let outcome = await setup.ensureGit()
        #expect(outcome.failureProblem == .appleToolsNotInstalled)
        #expect(clock.now - start == 45 * 60)
        // One check before asking Apple's window, then one every 10 s.
        #expect(runner.ran(xcodeSelect, "-p") == 1 + 45 * 6)
        #expect(!runner.commands.contains { $0.first == "/usr/bin/git" })
        #expect(lines.all.last == OnboardingProblem.appleToolsNotInstalled.logLine)
    }

    @Test func cancelledWaitStopsWithAppleToolsProblem() async throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let runner = FakeRunner { $0.first == xcodeSelect ? result(2) : nil }
        let clock = GitHubSetupClock(now: { 0 }, sleep: { _ in throw CancellationError() })
        let setup = GitHubSetup(home: home.path, roots: [], runner: runner, downloader: FakeGHDownloader(), clock: clock)
        #expect(await setup.ensureGit().failureProblem == .appleToolsNotInstalled)
        #expect(runner.ran(xcodeSelect, "-p") == 1)
    }

    @Test("gh sem Homebrew") func installsGHWithoutHomebrew() async throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let runner = FakeRunner()
        let entry = appToolsDirectory(home: home.path).appendingPathComponent("gh").path
        let setup = GitHubSetup(
            home: home.path, roots: [appToolsDirectory(home: home.path).path], runner: runner, downloader: FakeGHDownloader(),
            clock: FakeClock().clock, arch: "arm64"
        )
        let progress = Mutex<[GitHubSetupProgress]>([])
        let outcome = await setup.ensureGH { step in progress.withLock { $0.append(step) } }
        #expect(outcome == .success(entry))
        #expect(progress.withLock { $0 } == [.installingGH])
        // The official release, checked against its checksum and gh's notarized signature.
        #expect(runner.commands.contains { $0.first == "/usr/bin/shasum" })
        #expect(runner.commands.contains { $0.first == "/usr/bin/codesign" && $0.contains { $0.contains("VEKTX9H2N7") } })
        #expect(ToolPaths(home: home.path, path: "").gh == entry)
        #expect(try String(contentsOfFile: entry, encoding: .utf8) == "new gh")
    }

    @Test func recentGHIsKept() async throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let dir = try folderWith("gh", in: home)
        let gh = dir.appendingPathComponent("gh").path
        let runner = FakeRunner { $0 == [gh, "--version"] ? result(0, "gh version 2.40.0 (2023-12-07)\n") : nil }
        let setup = GitHubSetup(home: home.path, roots: [dir.path], runner: runner, downloader: FakeGHDownloader(), clock: FakeClock().clock)
        #expect(await setup.ensureGH() == .success(gh))
        #expect(runner.commands == [[gh, "--version"]])
    }

    @Test(arguments: ["gh version 2.39.9 (2023-11-01)\n", "something else\n", "gh version 2.40.0.1 (2024-01-01)\n"])
    func oldOrUnreadableGHIsReplaced(output: String) async throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let dir = try folderWith("gh", in: home)
        let gh = dir.appendingPathComponent("gh").path
        let runner = FakeRunner { $0 == [gh, "--version"] ? result(0, output) : nil }
        let setup = GitHubSetup(
            home: home.path, roots: [appToolsDirectory(home: home.path).path, dir.path], runner: runner,
            downloader: FakeGHDownloader(), clock: FakeClock().clock, arch: "arm64"
        )
        let entry = appToolsDirectory(home: home.path).appendingPathComponent("gh").path
        #expect(await setup.ensureGH() == .success(entry))
    }

    @Test func ghVersionParsing() {
        #expect(GitHubSetup.ghVersion("gh version 2.63.2 (2024-12-05)\nhttps://github.com/cli/cli/releases/tag/v2.63.2\n") == [2, 63, 2])
        #expect(GitHubSetup.ghVersion("gh version 3.0\n") == nil)
        #expect(GitHubSetup.ghVersion("gh version 2.40.0\n") == [2, 40, 0])
        #expect(GitHubSetup.ghVersion("gh version 2.40.0.1 (2024-01-01)\n") == nil)
        #expect(GitHubSetup.ghVersion("gh version 2.40.0-rc1\n") == nil)
        #expect(GitHubSetup.ghVersion("gh version 2.40.01x\n") == nil)
        #expect(GitHubSetup.atLeastMinimum([2, 40, 0]))
        #expect(GitHubSetup.atLeastMinimum([10, 0, 0]))
        #expect(!GitHubSetup.atLeastMinimum([2, 39, 99]))
    }

    @Test("liga o git ao gh sem logar a saída") func linksGitToGHWithoutLoggingOutput() throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let dir = try folderWith("gh", in: home)
        let gh = dir.appendingPathComponent("gh").path
        for status: Int32 in [0, 1] {
            let runner = FakeRunner { args in
                if args == [xcodeSelect, "-p"] || args == ["/usr/bin/git", "--version"] { return result(0) }
                return result(status, "user-invented", "user-invented token gho_invented")
            }
            let lines = Lines()
            let outcome = GitHubSetup.finishGitHubLogin(
                tools: ToolPaths(roots: [dir.path]), runner: runner, home: home.path, environment: ["HOME": "/elsewhere"]
            ) { lines.add($0) }
            #expect(runner.commands.last == [
                "/usr/bin/env", "-u", "GIT_CONFIG", "HOME=\(home.path)", "PATH=/usr/bin:\(dir.path):/bin",
                "GIT_CONFIG_GLOBAL=\(home.path)/.gitconfig", "XDG_CONFIG_HOME=\(home.path)/.config", "GH_CONFIG_DIR=\(home.path)/.config/gh",
                gh, "auth", "setup-git", "--hostname", "github.com",
            ])
            #expect(status == 0 ? (try? outcome.get()) != nil : outcome.failureProblem == .loginFailed)
            #expect(lines.all == [status == 0 ? GitHubSetupLog.setupGitDone.line() : GitHubSetupLog.setupGitFailed.line(exit: 1)])
            #expect(!lines.all.contains { $0.contains("user-invented") || $0.contains("gho_") })
        }
    }

    @Test func loginUsesTheGitThatPassedTheCheck() throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let ghDir = try folderWith("gh", in: home)
        let gitDir = try folderWith("git", in: home)
        let git = gitDir.appendingPathComponent("git").path
        let tools = ToolPaths(roots: [gitDir.path, ghDir.path])
        // A broken git first on PATH: the Apple git passes, and goes first on gh's PATH.
        let broken = FakeRunner { args in
            if args == [git, "--version"] { return result(1) }
            return args.first == "/usr/bin/env" || args == [xcodeSelect, "-p"] || args == ["/usr/bin/git", "--version"] ? result(0) : nil
        }
        #expect((try? GitHubSetup.finishGitHubLogin(tools: tools, runner: broken, home: home.path).get()) != nil)
        #expect(envValue(broken.commands.last, "PATH") == "/usr/bin:\(gitDir.path):\(ghDir.path):/bin")
        // A working git first: it is the one gh finds, and Apple's tools are never asked.
        let working = FakeRunner { args in args == [git, "--version"] || args.first == "/usr/bin/env" ? result(0) : nil }
        #expect((try? GitHubSetup.finishGitHubLogin(tools: tools, runner: working, home: home.path).get()) != nil)
        #expect(envValue(working.commands.last, "PATH") == "\(gitDir.path):\(ghDir.path):/bin")
        #expect(working.ran(xcodeSelect, "-p") == 0)
        // No git at all: gh is never run.
        let none = FakeRunner { _ in result(2) }
        #expect(GitHubSetup.finishGitHubLogin(tools: tools, runner: none, home: home.path).failureProblem == .loginFailed)
        #expect(!none.commands.contains { $0.first == "/usr/bin/env" })
    }

    @Test func loginUsesTheInjectedHome() async throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let dir = try folderWith("gh", in: home)
        let runner = FakeRunner { args in args.first == "/usr/bin/env" || args == [xcodeSelect, "-p"] || args == ["/usr/bin/git", "--version"] ? result(0) : nil }
        let setup = GitHubSetup(home: home.path, roots: [dir.path], runner: runner, downloader: FakeGHDownloader(), clock: FakeClock().clock)
        // The instance passes the process environment, whose HOME is never this temporary home: the login is isolated.
        #expect(ProcessInfo.processInfo.environment["HOME"] != home.path)
        #expect((try? setup.finishGitHubLogin().get()) != nil)
        #expect(envValue(runner.commands.last, "HOME") == home.path)
        #expect(envValue(runner.commands.last, "GIT_CONFIG_GLOBAL") == "\(home.path)/.gitconfig")
        #expect(runner.dirs.allSatisfy { $0.standardizedFileURL.path == home.standardizedFileURL.path })
    }

    @Test func linkToSystemGitCountsAsTheShortcut() throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let dir = home.appendingPathComponent("linked", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: dir.appendingPathComponent("git").path, withDestinationPath: "/usr/bin/git")
        let hop = home.appendingPathComponent("hop", isDirectory: true)
        try FileManager.default.createDirectory(at: hop, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: hop.appendingPathComponent("git").path, withDestinationPath: "../linked/git")
        for link in [dir, hop] {
            #expect(GitHubSetup.isSystemGit(link.appendingPathComponent("git").path))
            let runner = FakeRunner { $0 == [xcodeSelect, "-p"] ? result(2) : result(0) }
            let tools = ToolPaths(roots: [link.path])
            #expect(!GitHubSetup.gitReady(tools: tools, runner: runner))
            #expect(runner.commands == [[xcodeSelect, "-p"]])
        }
        #expect(!GitHubSetup.isSystemGit("/opt/homebrew/bin/git"))
    }

    @Test func aCheckPastTheDeadlineNeverCounts() async throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let clock = FakeClock(overshoot: 7), start = clock.now
        // The tools only show up after 45 minutes: a late check must not turn that into success.
        let runner = FakeRunner { args in
            if args == [xcodeSelect, "--install"] { return result(0) }
            if args == [xcodeSelect, "-p"] { return clock.now - start > 45 * 60 ? result(0) : result(2) }
            return nil
        }
        let setup = GitHubSetup(home: home.path, roots: [], runner: runner, downloader: FakeGHDownloader(), clock: clock.clock)
        #expect(await setup.ensureGit().failureProblem == .appleToolsNotInstalled)
        #expect(!runner.commands.contains { $0.first == "/usr/bin/git" })
        // Every sleep stays within the time left.
        #expect(clock.sleeps.allSatisfy { $0 <= 10 && $0 > 0 })
    }

    @Test func lastSleepIsCutToTheTimeLeft() async throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let clock = FakeClock(overshoot: 0.5)
        let runner = FakeRunner { $0 == [xcodeSelect, "--install"] ? result(0) : ($0.first == xcodeSelect ? result(2) : nil) }
        let setup = GitHubSetup(home: home.path, roots: [], runner: runner, downloader: FakeGHDownloader(), clock: clock.clock)
        _ = await setup.ensureGit()
        let total = clock.sleeps.reduce(0, +)
        #expect(clock.sleeps.last! < 10)
        #expect(total <= 45 * 60)
    }

    @Test("every log line is listed as machine-read") func machineRead() throws {
        let file = packageRoot.appendingPathComponent("Tests/CherryCoreTests/Fixtures/machine-read/GitHubSetup.txt")
        let listed = parseMachineRead(try String(contentsOf: file, encoding: .utf8))
        #expect(listed.missingReason == [])
        for line in GitHubSetupLog.allCases {
            #expect(listed.allowed.contains(line.rawValue), "\(line)")
        }
        #expect(untranslatedSentences(in: try sourceLines("Sources/CherryCore/GitHubSetup.swift"), allow: "GitHubSetup") == [])
    }

    @Test func inheritedGitConfigVariablesCannotMoveTheWrite() throws {
        guard let git = realGit() else { return }
        let home = try temporaryHome()
        let outside = try temporaryHome()
        defer {
            try? FileManager.default.removeItem(at: home)
            try? FileManager.default.removeItem(at: outside)
        }
        // A git wrapper outside /usr/bin, and a gh that writes the helper the way `gh auth setup-git` does.
        let bin = home.appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        for (name, body) in [("git", "exec \(git) \"$@\""), ("gh", "exec git config --global credential.https://github.com.helper '!gh auth git-credential'")] {
            let file = bin.appendingPathComponent(name)
            try Data("#!/bin/sh\n\(body)\n".utf8).write(to: file)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        }
        let tools = ToolPaths(roots: [bin.path])
        var inherited = tools.childEnvironment()
        inherited["HOME"] = outside.path
        inherited["GIT_CONFIG_GLOBAL"] = outside.appendingPathComponent("global").path
        inherited["XDG_CONFIG_HOME"] = outside.appendingPathComponent("xdg").path
        inherited["GIT_CONFIG"] = outside.appendingPathComponent("legacy").path
        let outcome = GitHubSetup.finishGitHubLogin(
            tools: tools, runner: ProcessRunner(environment: inherited), home: home.path, environment: inherited
        )
        #expect((try? outcome.get()) != nil)
        let written = try String(contentsOf: home.appendingPathComponent(".gitconfig"), encoding: .utf8)
        #expect(written.contains("gh auth git-credential"))
        #expect(try FileManager.default.contentsOfDirectory(atPath: outside.path).isEmpty)
    }

    @Test func normalLoginKeepsTheActiveGitConfig() throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let dir = try folderWith("gh", in: home)
        let gh = dir.appendingPathComponent("gh").path
        let runner = FakeRunner { _ in result(0) }
        let environment = ["HOME": home.path, "GIT_CONFIG_GLOBAL": home.appendingPathComponent("tmp/global").path]
        let outcome = GitHubSetup.finishGitHubLogin(tools: ToolPaths(roots: [dir.path]), runner: runner, home: home.path, environment: environment)
        #expect((try? outcome.get()) != nil)
        let command = try #require(runner.commands.last)
        #expect(command == ["/usr/bin/env", "PATH=/usr/bin:\(dir.path):/bin", gh, "auth", "setup-git", "--hostname", "github.com"])
        #expect(envValue(command, "GIT_CONFIG_GLOBAL") == nil)
        #expect(envValue(command, "HOME") == nil)
        #expect(!command.contains("-u") && !command.contains("GIT_CONFIG"))
        #expect(runner.dirs.last?.standardizedFileURL.path == home.standardizedFileURL.path)
    }

    @Test func ghKeepsReadingItsLoginWhereItWasSaved() throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let tools = ToolPaths(roots: [try folderWith("gh", in: home).path])
        func loginDir(_ env: [String: String]) -> String? {
            let runner = FakeRunner { _ in result(0) }
            _ = GitHubSetup.finishGitHubLogin(tools: tools, runner: runner, home: "/h", environment: env.merging(["HOME": "/other"]) { a, _ in a })
            return envValue(runner.commands.last, "GH_CONFIG_DIR")
        }
        #expect(loginDir(["GH_CONFIG_DIR": "/a/gh", "XDG_CONFIG_HOME": "/x"]) == "/a/gh")
        #expect(loginDir(["XDG_CONFIG_HOME": "/x"]) == "/x/gh")
        #expect(loginDir([:]) == "/h/.config/gh")
    }

    @Test func aCheckThatEndsPastTheDeadlineNeverCounts() async throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let clock = FakeClock(), start = clock.now
        // The check that starts at exactly 45 minutes takes one second; the tools are there by then.
        let runner = FakeRunner { args in
            if args == [xcodeSelect, "--install"] { return result(0) }
            if args == [xcodeSelect, "-p"] {
                guard clock.now - start >= 45 * 60 else { return result(2) }
                clock.advance(1)
                return result(0)
            }
            return args == ["/usr/bin/git", "--version"] ? result(0) : nil
        }
        let setup = GitHubSetup(home: home.path, roots: [], runner: runner, downloader: FakeGHDownloader(), clock: clock.clock)
        #expect(await setup.ensureGit().failureProblem == .appleToolsNotInstalled)
        #expect(clock.now - start == 45 * 60 + 1)
    }

    #if os(macOS)
    @Test func anotherSpellingOfUsrBinIsTheShortcut() {
        // The Mac's disk ignores case: `/USR/BIN/git` is the same file.
        guard FileManager.default.fileExists(atPath: "/USR/BIN") else { return }
        #expect(GitHubSetup.isSystemGit("/USR/BIN/git"))
        #expect(GitHubSetup.isSystemGit("/usr//bin/./git"))
    }
    #endif

    @Test func loginWithoutGHFails() {
        let runner = FakeRunner()
        #expect(GitHubSetup.finishGitHubLogin(tools: ToolPaths(roots: []), runner: runner).failureProblem == .loginFailed)
        #expect(runner.commands.isEmpty)
    }

    @Test func noHomebrewSudoOrTerminal() async throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let probes = Mutex(0)
        let runner = FakeRunner { args in
            if args.contains("setup-git") || args == [xcodeSelect, "--install"] { return result(0) }
            guard args == [xcodeSelect, "-p"] else { return nil }
            return probes.withLock { $0 += 1; return $0 } >= 2 ? result(0) : result(2)
        }
        let setup = GitHubSetup(
            home: home.path, roots: [appToolsDirectory(home: home.path).path], runner: runner, downloader: FakeGHDownloader(),
            clock: FakeClock().clock, arch: "arm64"
        )
        #expect((try? await setup.ensureGit().get()) != nil)
        #expect((try? await setup.ensureGH().get()) != nil)
        #expect((try? setup.finishGitHubLogin().get()) != nil)
        let words = runner.commands.flatMap { $0 }
        #expect(runner.ran(xcodeSelect, "--install") == 1)
        #expect(words.contains("setup-git"))
        for banned in ["brew", "sudo", "Terminal"] {
            #expect(!words.contains { $0.localizedCaseInsensitiveContains(banned) }, "\(banned)")
        }
    }
}

private extension Result {
    var failureProblem: Failure? {
        if case let .failure(problem) = self { return problem }
        return nil
    }
}
