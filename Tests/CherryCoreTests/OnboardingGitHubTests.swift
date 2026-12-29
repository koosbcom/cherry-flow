import Foundation
import Synchronization
import Testing
@testable import CherryCore

private let ghAsset = "gh_2.63.0_macOS_arm64.zip"
private let ghSums = "gh_2.63.0_checksums.txt"
private let ghBinary = "gh_2.63.0_macOS_arm64/bin/gh"
private let ghSum = String(repeating: "c", count: 64)
private let xcodeSelect = "/usr/bin/xcode-select"

private struct Probe: ConnectivityProbe {
    let online: Bool
    func isOnline() async -> Bool { online }
}

/// Serves an invented gh release from memory and counts every download.
private final class Downloads: ToolDownloader, Sendable {
    private let calls = Mutex(0)
    var count: Int { calls.withLock { $0 } }

    func data(_ url: URL) async throws -> Data {
        calls.withLock { $0 += 1 }
        let assets = [ghAsset, ghSums].map { ["name": $0, "browser_download_url": "https://example.invalid/\($0)"] }
        return try JSONSerialization.data(withJSONObject: ["tag_name": "v2.63.0", "assets": assets])
    }

    func file(_ url: URL, to: URL) async throws {
        calls.withLock { $0 += 1 }
        let body = url.lastPathComponent == ghSums ? "\(ghSum)  \(ghAsset)\n" : "zip bytes"
        try Data(body.utf8).write(to: to)
    }
}

/// A Mac with no git and no gh: Apple's tools arrive once their install was asked for, gh signs in through the fake
/// sign-in. Records every command; only file moves inside the temporary home run for real.
private final class Mac: CommandRunner, Sendable {
    struct State {
        var commands: [[String]] = []
        var appleToolsAsked = false
        var loggedIn = false
        /// Signed in to a GitHub Enterprise host only: a status check for every host passes, one for github.com fails.
        var enterpriseOnly = false
        var setupGitExit: Int32 = 0
        /// The helper `gh auth setup-git` left in git's config, as gh writes it; nil before it ran.
        var helper: String?
        var ghVersion = "2.63.0"
    }

    let state = Mutex(State())
    var commands: [[String]] { state.withLock { $0.commands } }

    func ran(_ test: ([String]) -> Bool) -> Int { commands.filter(test).count }
    var setupGitCalls: Int { ran { $0.suffix(4) == ["auth", "setup-git", "--hostname", "github.com"] } }

    func run(_ args: [String], in dir: URL) -> CommandResult {
        state.withLock { $0.commands.append(args) }
        let ok = CommandResult(status: 0, out: "", err: "")
        if args == [xcodeSelect, "-p"] { return state.withLock { $0.appleToolsAsked } ? ok : CommandResult(status: 2, out: "", err: "") }
        if args == [xcodeSelect, "--install"] {
            state.withLock { $0.appleToolsAsked = true }
            return CommandResult(status: 0, out: "xcode-select: note: install requested for command line developer tools\n", err: "")
        }
        if args.dropFirst().starts(with: ["auth", "status"]) {
            let signedIn = state.withLock { $0.loggedIn || ($0.enterpriseOnly && !args.contains("--hostname")) }
            return signedIn ? ok : CommandResult(status: 1, out: "", err: "")
        }
        if args.contains("setup-git") {
            let gh = args[args.firstIndex(of: "auth")! - 1]
            let exit = state.withLock { current in
                if current.setupGitExit == 0 { current.helper = "!'\(gh)' auth git-credential" }
                return current.setupGitExit
            }
            return CommandResult(status: exit, out: "", err: "")
        }
        if args.contains("--get-regexp") {
            // `git config -z`: the blank reset gh writes first, then its helper.
            let key = "credential.https://github.com.helper"
            return state.withLock { $0.helper }.map { CommandResult(status: 0, out: "\(key)\n\0\(key)\n\($0)\0", err: "") }
                ?? CommandResult(status: 1, out: "", err: "")
        }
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
            if args.last == "--version" {
                return CommandResult(status: 0, out: "gh version \(state.withLock { $0.ghVersion }) (2026-01-01)\n", err: "")
            }
            guard ["/bin/chmod", "/bin/cp", "/bin/mv", "/bin/rm"].contains(args.first ?? "") else {
                return CommandResult(status: 127, out: "", err: "")
            }
            return ProcessRunner().run(args, in: dir)
        }
    }
}

/// Moves forward only when the code sleeps.
private func fakeClock() -> GitHubSetupClock {
    let time = Mutex<TimeInterval>(1000)
    return GitHubSetupClock(now: { time.withLock { $0 } }, sleep: { seconds in time.withLock { $0 += seconds } })
}

/// How each GitHub sign-in ends, in order; the last one repeats.
private enum Ending: Sendable {
    case connects
    case cancelled
}

private final class GitHubWorld: Sendable {
    let home: URL
    let mac = Mac()
    let downloads = Downloads()
    let endings: Mutex<[Ending]>
    let logins = Mutex(0)
    let changes = Mutex<[OnboardingState]>([])
    let agentCalls = Mutex(0)

    init(endings: [Ending] = [.connects]) throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("cf-onboarding-github-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        self.endings = Mutex(endings)
    }

    func remove() { try? FileManager.default.removeItem(at: home) }

    @Sendable func record(_ change: OnboardingState) async { changes.withLock { $0.append(change) } }

    var labels: [String] { changes.withLock { $0 }.map(label) }

    /// `process` keeps the production sign-in (`LoginCapture` with gh's real arguments) and fakes only the command.
    func onboarding(online: Bool = true, process: (any LoginProcess & Sendable)? = nil) -> Onboarding {
        let setup = GitHubSetup(
            home: home.path, roots: [appToolsDirectory(home: home.path).path], runner: mac, downloader: downloads,
            clock: fakeClock(), arch: "arm64"
        )
        let github = process.map { process in
            GitHubOnboarding(setup: setup, loggedIn: nil, login: nil, process: { process })
        } ?? GitHubOnboarding(setup: setup, login: { [self] _ in
            logins.withLock { $0 += 1 }
            let ending = endings.withLock { $0.count > 1 ? $0.removeFirst() : $0[0] }
            let (events, continuation) = AsyncStream<LoginEvent>.makeStream()
            continuation.yield(.deviceCode("ABCD-1234", URL(string: "https://github.com/login/device")!))
            switch ending {
            case .connects:
                mac.state.withLock { $0.loggedIn = true }
                continuation.yield(.connected)
            case .cancelled:
                continuation.yield(.problem(.loginCancelled))
            }
            continuation.finish()
            return LoginSession(events: events) {}
        })
        return Onboarding(
            runner: { [self] _ in mac },
            locate: { [self] _ in agentCalls.withLock { $0 += 1 }; return nil },
            connectivity: Probe(online: online),
            setup: { [self] _, _ in agentCalls.withLock { $0 += 1 }; return .failure(.installFailed) },
            login: { [self] _, _ in
                agentCalls.withLock { $0 += 1 }
                return LoginSession(events: AsyncStream { $0.finish() }) {}
            },
            github: github,
            home: home
        )
    }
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

private func label(_ state: OnboardingState) -> String {
    switch state {
    case .needsConsent: "needsConsent"
    case .notFound: "notFound"
    case .waitingForAppleTools: "waitingForAppleTools"
    case .notAvailableInTestMode: "notAvailableInTestMode"
    case .installing: "installing"
    case .updating: "updating"
    case .needsFix: "needsFix"
    case .fixing: "fixing"
    case .needsLogin: "needsLogin"
    case .waitingForLogin: "waitingForLogin"
    case .connected: "connected"
    case .problem(let problem): "problem(\(problem.rawValue))"
    }
}

@Suite struct OnboardingGitHubTests {
    @Test("GitHub do zero")
    func fromNothing() async throws {
        let world = try GitHubWorld()
        defer { world.remove() }
        let onboarding = world.onboarding()
        #expect(onboarding.inspect(.github) == .notFound)
        let final = await onboarding.connect(.github, onChange: world.record)
        #expect(world.labels + [label(final)] == ["waitingForAppleTools", "installing", "waitingForLogin", "connected"])
        #expect(world.mac.ran { $0 == [xcodeSelect, "--install"] } == 1)
        #expect(world.downloads.count > 0)
        #expect(world.mac.setupGitCalls == 1)
        // git is pointed at the login only after the sign-in said Connected.
        let lastStatus = try #require(world.mac.commands.lastIndex { $0.dropFirst().starts(with: ["auth", "status"]) })
        let setupGit = try #require(world.mac.commands.firstIndex { $0.contains("setup-git") })
        #expect(lastStatus < setupGit)
        #expect(world.agentCalls.withLock { $0 } == 0)
        #expect(onboarding.inspect(.github) == .connected)
    }

    @Test("GitHub sem internet")
    func offline() async throws {
        let world = try GitHubWorld()
        defer { world.remove() }
        let final = await world.onboarding(online: false).connect(.github, onChange: world.record)
        #expect(final == .problem(.offline))
        #expect(world.labels.isEmpty)
        #expect(world.mac.ran { $0.first == xcodeSelect } == 0)
        #expect(world.downloads.count == 0)
        #expect(world.logins.withLock { $0 } == 0)
    }

    @Test("GitHub cancelado e Tentar de novo")
    func cancelledThenRetry() async throws {
        let world = try GitHubWorld(endings: [.cancelled, .connects])
        defer { world.remove() }
        let onboarding = world.onboarding()
        #expect(await onboarding.connect(.github, onChange: world.record) == .problem(.loginCancelled))
        #expect(world.mac.setupGitCalls == 0)
        world.changes.withLock { $0 = [] }
        #expect(await onboarding.retry(.github, onChange: world.record) == .connected)
        // Try again starts over from the internet check; git and gh are already there, so it goes straight to the sign-in.
        #expect(world.labels == ["waitingForLogin"])
        #expect(world.logins.withLock { $0 } == 2)
        #expect(world.mac.setupGitCalls == 1)
    }

    @Test("GitHub não conta como agente")
    func notAnAgent() async throws {
        let world = try GitHubWorld()
        defer { world.remove() }
        let state = await world.onboarding().connect(.github, onChange: world.record)
        #expect(state == .connected)
        let states: [OnboardingTarget: OnboardingState] = [.github: state, .agent(.codex): .problem(.offline)]
        let connected = connectedAgents(states)
        #expect(connected.isEmpty)
        var settings = AppSettings()
        finishOnboarding(settings: &settings, connected: connected)
        #expect(settings.connectedProviders == nil)
        #expect(onboardingNeeded(connected: connected))
        #expect(connectedAgents(states.merging([.agent(.codex): .connected]) { $1 }) == [.codex])
    }

    @Test func alreadySignedInOnlyPointsGitAtTheLogin() async throws {
        let world = try GitHubWorld()
        defer { world.remove() }
        let onboarding = world.onboarding()
        #expect(await onboarding.connect(.github, onChange: world.record) == .connected)
        world.changes.withLock { $0 = [] }
        #expect(onboarding.inspect(.github) == .connected)
        #expect(await onboarding.connect(.github, onChange: world.record) == .connected)
        #expect(world.labels.isEmpty)
        #expect(world.logins.withLock { $0 } == 1)
        #expect(world.mac.setupGitCalls == 2)
    }

    @Test func setupGitFailingIsAProblem() async throws {
        let world = try GitHubWorld()
        defer { world.remove() }
        world.mac.state.withLock { $0.setupGitExit = 1 }
        let onboarding = world.onboarding()
        #expect(await onboarding.connect(.github, onChange: world.record) == .problem(.loginFailed))
        world.mac.state.withLock { $0.setupGitExit = 0 }
        #expect(await onboarding.retry(.github, onChange: world.record) == .connected)
    }

    @Test func closedOnboardingStartsNothing() async throws {
        let world = try GitHubWorld()
        defer { world.remove() }
        let onboarding = world.onboarding()
        let task = Task { await onboarding.connect(.github, onChange: world.record) }
        task.cancel()
        #expect(await task.value == .problem(.loginCancelled))
        #expect(world.mac.setupGitCalls == 0)
        #expect(world.logins.withLock { $0 } == 0)
    }

    @Test func gitHubHasNoSettingsStep() async throws {
        let world = try GitHubWorld()
        defer { world.remove() }
        #expect(await world.onboarding().applyFix(.github, onChange: world.record) == .connected)
        #expect(!world.labels.contains("needsFix") && !world.labels.contains("fixing"))
    }

    @Test("F2 an Enterprise-only login still signs in to github.com")
    func enterpriseOnlyStillSignsIn() async throws {
        let world = try GitHubWorld()
        defer { world.remove() }
        world.mac.state.withLock { $0.enterpriseOnly = true }
        let onboarding = world.onboarding()
        #expect(await onboarding.connect(.github, onChange: world.record) == .connected)
        #expect(world.logins.withLock { $0 } == 1)
        #expect(world.labels.contains("waitingForLogin"))
        let checks = world.mac.commands.filter { $0.dropFirst().starts(with: ["auth", "status"]) }
        #expect(!checks.isEmpty && checks.allSatisfy { $0.suffix(2) == ["--hostname", "github.com"] })
    }

    @Test("F3 reopening after git setup failed is not Connected")
    func reopenAfterSetupGitFailure() async throws {
        let world = try GitHubWorld()
        defer { world.remove() }
        world.mac.state.withLock { $0.setupGitExit = 1 }
        #expect(await world.onboarding().connect(.github, onChange: world.record) == .problem(.loginFailed))
        // A new window is a new onboarding: gh says signed in, but git was never pointed at the login.
        let reopened = world.onboarding()
        #expect(reopened.inspect(.github) == .needsLogin)
        world.mac.state.withLock { $0.setupGitExit = 0 }
        #expect(await reopened.connect(.github, onChange: world.record) == .connected)
        #expect(world.logins.withLock { $0 } == 1)
        #expect(world.onboarding().inspect(.github) == .connected)
    }

    @Test("F1 connect launches gh with flags gh 2.40.0 and 2.63.0 know, no --clipboard")
    func connectLaunchesGHWithOldFlags() async throws {
        let world = try GitHubWorld()
        defer { world.remove() }
        let process = GHLoginProcess(mac: world.mac)
        let final = await world.onboarding(process: process).connect(.github, onChange: world.record)
        #expect(final == .connected)
        let gh = appToolsDirectory(home: world.home.path).appendingPathComponent("gh").path
        #expect(process.started == [gh, "auth", "login", "--hostname", "github.com", "--web", "--git-protocol", "https"])
        #expect(process.started?.contains("--clipboard") == false)
        // The code and page came from gh's output, not the clipboard.
        let sessions = world.changes.withLock { $0 }.compactMap { state -> LoginSession? in
            if case let .waitingForLogin(session) = state { return session }
            return nil
        }
        let session = try #require(sessions.first)
        var events: [LoginEvent] = []
        for await event in session.events { events.append(event) }
        #expect(events.first == .deviceCode("ABCD-1234", URL(string: "https://github.com/login/device")!))
        #expect(world.mac.setupGitCalls == 1)
    }

    @Test("F3 git's helper resets decide; only this gh counts", arguments: [
        // (lines of ~/.gitconfig, Connected)
        (["[credential \"https://github.com\"]", "\thelper =", "\thelper = !'GH' auth git-credential"], true),
        (["[credential \"https://github.com\"]", "\thelper = !'GH' auth git-credential", "\thelper ="], false),
        (["[credential]", "\thelper = !'GH' auth git-credential", "[credential \"https://github.com\"]", "\thelper ="], false),
        (["[credential]", "\thelper =", "\thelper = !'GH' auth git-credential"], true),
        (["[credential \"https://github.com\"]", "\thelper = !/invented/other/gh auth git-credential"], false),
        (["[credential \"https://github.com\"]", "\thelper = !'GH' auth status"], false),
        (["[credential \"https://gitlab.com\"]", "\thelper = !'GH' auth git-credential"], false),
    ])
    func helperResetsWithRealGit(lines: [String], connected: Bool) throws {
        guard let git = realGit() else { return }
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("cf-gh helper \(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let ghDir = home.appendingPathComponent("tools bin", isDirectory: true)
        try FileManager.default.createDirectory(at: ghDir, withIntermediateDirectories: true)
        let gh = ghDir.appendingPathComponent("gh")
        try Data("#!/bin/sh\nexit 1\n".utf8).write(to: gh)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: gh.path)
        // Linux keeps git in /usr/bin, which counts as Apple's shortcut, so git is reached through a script here.
        let gitLink = ghDir.appendingPathComponent("git")
        try Data("#!/bin/sh\nexec '\(git)' \"$@\"\n".utf8).write(to: gitLink)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: gitLink.path)
        let config = lines.joined(separator: "\n").replacingOccurrences(of: "GH", with: gh.path) + "\n"
        try Data(config.utf8).write(to: home.appendingPathComponent(".gitconfig"))
        let setup = GitHubSetup(
            home: home.path, roots: [ghDir.path], runner: ProcessRunner(),
            downloader: Downloads(), clock: fakeClock()
        )
        let github = GitHubOnboarding(setup: setup, loggedIn: { true })
        #expect(github.gitUsesGH(environment: ["HOME": "/invented/elsewhere"]) == connected)
    }

    @Test func helperWordsFollowTheShell() {
        #expect(GitHubOnboarding.shellWords("'/a b/gh' auth git-credential") == ["/a b/gh", "auth", "git-credential"])
        #expect(GitHubOnboarding.shellWords(#""/a b/gh" auth  git-credential"#) == ["/a b/gh", "auth", "git-credential"])
        #expect(GitHubOnboarding.shellWords(#"/a\ b/gh auth git-credential"#) == ["/a b/gh", "auth", "git-credential"])
        #expect(GitHubOnboarding.shellWords("'/a b/gh auth") == nil)
        #expect(GitHubOnboarding.effectiveHelpers(configZ: "credential.helper\nosxkeychain\0credential.https://github.com.helper\0") == [])
    }
}

/// Plays gh's `auth login --web` without a terminal: records the command, prints the code and the page as gh does,
/// and leaves the fake Mac signed in, as finishing the page would.
private final class GHLoginProcess: LoginProcess, Sendable {
    private let mac: Mac
    private let state = Mutex<(args: [String]?, continuation: AsyncStream<String>.Continuation?)>((nil, nil))
    var started: [String]? { state.withLock { $0.args } }
    var exitStatus: Int32? { nil }

    init(mac: Mac) { self.mac = mac }

    func start(_ args: [String], environment: [String: String]) -> AsyncStream<String> {
        let (stream, continuation) = AsyncStream<String>.makeStream()
        state.withLock { $0 = (args, continuation) }
        continuation.yield("! First copy your one-time code: ABCD-1234")
        continuation.yield("Open this URL to continue in your web browser: https://github.com/login/device")
        mac.state.withLock { $0.loggedIn = true }
        return stream
    }

    func write(_ text: String) {}
    func terminate() { state.withLock { $0.continuation?.finish() } }
}
