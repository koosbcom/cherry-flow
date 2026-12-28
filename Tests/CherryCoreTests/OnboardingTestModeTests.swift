import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Synchronization
import Testing
@testable import CherryCore

// CF-650: `--onboarding-test` runs the Provider setup on a new, empty test home inside
// `~/Library/Caches/Cherry Flow/onboarding-test/<run>`, so S1 to S5 can be tried on the person's own Mac account.
// A fake "real" home stands in for the person's: its files must come out of a full fake run byte for byte the same.

private let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/simple-onboarding")

/// Invented secrets in the app's own environment. None of them may reach a child process.
private let inventedSecrets: [String: String] = [
    "ANTHROPIC_API_KEY": "invented-anthropic-value-650",
    "OPENAI_API_KEY": "invented-openai-value-650",
    "GH_TOKEN": "invented-gh-value-650",
    "GITHUB_TOKEN": "invented-github-value-650",
    "CLAUDE_CODE_OAUTH_TOKEN": "invented-oauth-value-650",
    "AWS_SECRET_ACCESS_KEY": "invented-aws-value-650",
    "MY_SERVICE_PASSWORD": "invented-password-value-650",
    "NPM_CONFIG_AUTH": "invented-npm-value-650",
]

/// The person's own environment, with tools outside the test home on the PATH and the invented secrets.
private func personEnvironment(realHome: URL, outside: URL) -> [String: String] {
    var base = inventedSecrets
    base["HOME"] = realHome.path
    base["PATH"] = "\(outside.path):/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
    base["LANG"] = "en_US.UTF-8"
    base["USER"] = "invented-user"
    base["CODEX_HOME"] = realHome.appendingPathComponent(".codex").path
    base["CLAUDE_CONFIG_DIR"] = realHome.appendingPathComponent(".claude").path
    base["GIT_CONFIG_GLOBAL"] = realHome.appendingPathComponent(".gitconfig").path
    return base
}

/// The person's real files the run must leave alone.
private let realFiles: [String: String] = [
    ".claude/settings.json": #"{"theme":"dark"}"#,
    ".claude/.credentials.json": #"{"invented":"real-login"}"#,
    ".claude.json": #"{"numStartups":3}"#,
    ".codex/config.toml": "model = \"invented\"\n",
    ".codex/auth.json": #"{"invented":"real-codex-login"}"#,
    ".config/gh/hosts.yml": "github.com:\n  user: invented-owner\n",
    ".gitconfig": "[user]\n\tname = Invented Person\n",
    "Library/Application Support/Cherry Flow/settings.json": #"{"models":{}}"#,
    ".local/bin/claude": "#!/bin/sh\nexit 0\n",
]

private struct Sandbox {
    let base: URL
    let realHome: URL
    let outside: URL
    let mode: OnboardingTestMode

    init() throws {
        base = FileManager.default.temporaryDirectory.appendingPathComponent("cf-650-\(UUID().uuidString)", isDirectory: true)
        realHome = base.appendingPathComponent("home", isDirectory: true)
        outside = base.appendingPathComponent("installed/bin", isDirectory: true)
        for (path, text) in realFiles {
            let file = realHome.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: file)
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: realHome.appendingPathComponent(".local/bin/claude").path)
        // The CLIs installed on this Mac, outside the test home.
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        for name in ["claude", "codex", "gh", "node", "brew", "agy"] {
            let file = outside.appendingPathComponent(name)
            try Data("#!/bin/sh\nexit 0\n".utf8).write(to: file)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        }
        mode = OnboardingTestMode(realHome: realHome, run: "run-650")
    }

    var environment: [String: String] { personEnvironment(realHome: realHome, outside: outside) }

    func remove() { try? FileManager.default.removeItem(at: base) }

    /// Every item under the real home outside the test home: kind and bytes.
    func snapshot() -> [String: String] {
        var items: [String: String] = [:]
        let skip = mode.home.standardizedFileURL.path
        guard let walker = FileManager.default.enumerator(at: realHome, includingPropertiesForKeys: nil, options: []) else { return items }
        for case let url as URL in walker {
            let path = url.standardizedFileURL.path
            if path == skip || path.hasPrefix(skip + "/") { continue }
            let relative = String(path.dropFirst(realHome.standardizedFileURL.path.count))
            if let target = try? FileManager.default.destinationOfSymbolicLink(atPath: path) {
                items[relative] = "link " + target
            } else if (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
                items[relative] = "folder"
            } else {
                items[relative] = (try? Data(contentsOf: url)).map { "file " + $0.base64EncodedString() } ?? "unreadable"
            }
        }
        return items
    }

    func inside(_ path: String) -> Bool {
        let home = mode.home.standardizedFileURL.path
        let standard = URL(fileURLWithPath: path).standardizedFileURL.path
        return standard == home || standard.hasPrefix(home + "/")
    }
}

/// Time for Apple's window that moves only when the setup sleeps.
private final class InstantClock: Sendable {
    private let time = Mutex<TimeInterval>(0)
    var clock: GitHubSetupClock {
        GitHubSetupClock(now: { [self] in time.withLock { $0 } }, sleep: { [self] seconds in time.withLock { $0 += seconds } })
    }
}

/// The Mac under the test home: answers the CLIs the test home has, serves the invented releases, and records every
/// command with the folder and environment it ran with, and every sign-in with its environment.
private final class TestModeMac: ToolDownloader, ConnectivityProbe, Sendable {
    struct Command: Sendable {
        let args: [String]
        let dir: String
        let environment: [String: String]
    }

    private struct State {
        var commands: [Command] = []
        var logins: [Command] = []
        var unexpected: [[String]] = []
        var signedIn: Set<String> = []
        var online = true
        var gitUsesGH = false
    }
    private let state = Mutex(State())
    private let real = ProcessRunner(environment: ["PATH": "/usr/bin:/bin"])
    let clock = InstantClock()

    var commands: [Command] { state.withLock { $0.commands } }
    var logins: [Command] { state.withLock { $0.logins } }
    var unexpected: [[String]] { state.withLock { $0.unexpected } }
    func setOnline(_ online: Bool) { state.withLock { $0.online = online } }
    /// A sign-in the CLI would find somewhere the test home does not hold, such as a real Keychain item.
    func signedInElsewhere(_ tool: String) { state.withLock { _ = $0.signedIn.insert(tool) } }

    var pieces: OnboardingTestPieces {
        OnboardingTestPieces(
            agentRunner: { [self] _, environment in Recorder(mac: self, environment: environment) },
            runner: { [self] environment in Recorder(mac: self, environment: environment) },
            downloader: self,
            connectivity: self,
            loginProcess: { [self] in Login(mac: self) },
            clock: clock.clock,
            pause: { _ in try? await Task.sleep(for: .milliseconds(5)) },
            arch: "arm64"
        )
    }

    struct Recorder: CommandRunner {
        let mac: TestModeMac
        let environment: [String: String]
        func run(_ args: [String], in dir: URL) -> CommandResult { mac.run(args, in: dir, environment: environment) }
    }

    final class Login: LoginProcess {
        private let mac: TestModeMac
        private let output = Mutex<(continuation: AsyncStream<String>.Continuation?, exit: Int32?)>((nil, nil))
        init(mac: TestModeMac) { self.mac = mac }
        var exitStatus: Int32? { output.withLock { $0.exit } }

        func start(_ args: [String], environment: [String: String]) -> AsyncStream<String> {
            let (lines, continuation) = AsyncStream<String>.makeStream()
            output.withLock { $0.continuation = continuation }
            let tool = URL(fileURLWithPath: args.first ?? "").lastPathComponent
            mac.state.withLock { current in
                current.logins.append(Command(args: args, dir: "", environment: environment))
                current.signedIn.insert(tool)
            }
            if tool == "gh" {
                continuation.yield("! First copy your one-time code: 1A2B-3C4D")
                continuation.yield("Open this URL to continue in your web browser: https://github.com/login/device")
            }
            finish(exit: 0)
            return lines
        }

        func finish(exit: Int32) {
            let continuation = output.withLock { current -> AsyncStream<String>.Continuation? in
                guard current.exit == nil else { return nil }
                current.exit = exit
                defer { current.continuation = nil }
                return current.continuation
            }
            continuation?.finish()
        }

        func write(_ text: String) {}
        func terminate() { finish(exit: 143) }
    }

    func isOnline() async -> Bool { state.withLock { $0.online } }

    func data(_ url: URL) async throws -> Data {
        guard state.withLock({ $0.online }) else { throw URLError(.notConnectedToInternet) }
        switch url.absoluteString {
        case "https://api.github.com/repos/openai/codex/releases/latest": return try Data(contentsOf: fixtures.appendingPathComponent("codex-release.json"))
        case "https://api.github.com/repos/cli/cli/releases/latest": return try Data(contentsOf: fixtures.appendingPathComponent("gh-release.json"))
        default: throw ToolDownloadHTTPError(status: 404)
        }
    }

    func file(_ url: URL, to: URL) async throws {
        guard state.withLock({ $0.online }) else { throw URLError(.notConnectedToInternet) }
        let source = fixtures.appendingPathComponent(url.lastPathComponent)
        guard url.host == "github.com", FileManager.default.fileExists(atPath: source.path) else { throw ToolDownloadHTTPError(status: 404) }
        try FileManager.default.copyItem(at: source, to: to)
    }

    private static let ok = CommandResult(status: 0, out: "", err: "")

    private func unexpected(_ args: [String]) -> CommandResult {
        state.withLock { $0.unexpected.append(args) }
        return CommandResult(status: 127, out: "", err: "")
    }

    func run(_ args: [String], in dir: URL, environment: [String: String]) -> CommandResult {
        state.withLock { $0.commands.append(Command(args: args, dir: dir.path, environment: environment)) }
        guard let program = args.first else { return unexpected(args) }
        let rest = Array(args.dropFirst())
        switch program {
        case "/usr/bin/curl":
            guard args.last == "https://claude.ai/install.sh", let at = args.firstIndex(of: "-o"), at + 1 < args.count else { return unexpected(args) }
            guard state.withLock({ $0.online }) else { return CommandResult(status: 6, out: "", err: "") }
            do {
                try FileManager.default.copyItem(at: fixtures.appendingPathComponent("claude-install.sh"), to: URL(fileURLWithPath: args[at + 1]))
                return Self.ok
            } catch {
                return CommandResult(status: 23, out: "", err: "")
            }
        case "/bin/bash":
            // The official script lays out Claude Code in the HOME it runs with.
            guard rest.count == 1, let home = environment["HOME"] else { return unexpected(args) }
            do {
                let root = URL(fileURLWithPath: home, isDirectory: true)
                let binary = root.appendingPathComponent(".local/share/claude/versions/2.1.400")
                try FileManager.default.createDirectory(at: binary.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data("#!/bin/sh\nexit 0\n".utf8).write(to: binary)
                try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
                let launcher = root.appendingPathComponent(".local/bin/claude")
                try FileManager.default.createDirectory(at: launcher.deletingLastPathComponent(), withIntermediateDirectories: true)
                try FileManager.default.createSymbolicLink(atPath: launcher.path, withDestinationPath: binary.path)
                return Self.ok
            } catch {
                return CommandResult(status: 1, out: "", err: "")
            }
        case "/usr/bin/shasum":
            return FileManager.default.isExecutableFile(atPath: program) ? real.run(args, in: dir) : real.run(["/usr/bin/sha256sum", args[args.count - 1]], in: dir)
        case "/usr/bin/tar", "/bin/chmod", "/bin/cp", "/bin/mv", "/bin/rm":
            return real.run(args, in: dir)
        case "/usr/bin/zipinfo", "/usr/bin/ditto":
            if FileManager.default.isExecutableFile(atPath: program) { return real.run(args, in: dir) }
            let folder = "gh_2.63.0_macOS_arm64"
            if program == "/usr/bin/zipinfo" { return CommandResult(status: 0, out: "\(folder)/\n\(folder)/bin/\n\(folder)/bin/gh\n", err: "") }
            do {
                try FileManager.default.copyItem(at: fixtures.appendingPathComponent(folder), to: URL(fileURLWithPath: args[args.count - 1]).appendingPathComponent(folder))
                return Self.ok
            } catch {
                return CommandResult(status: 1, out: "", err: "")
            }
        case "/usr/bin/codesign": return Self.ok
        case "/usr/bin/xattr": return rest.first == "-p" ? CommandResult(status: 1, out: "", err: "") : Self.ok
        case "/usr/bin/xcode-select":
            return rest == ["-p"] ? CommandResult(status: 0, out: "/Library/Developer/CommandLineTools\n", err: "") : unexpected(args)
        case "/usr/bin/git":
            if rest == ["--version"] { return CommandResult(status: 0, out: "git version 2.50.1 (Apple Git-155)\n", err: "") }
            if rest == ["config", "-z", "--get-regexp", #"^credential\..*helper$"#] { return gitHelpers() }
            return unexpected(args)
        case "/usr/bin/env":
            if rest.suffix(4) == ["auth", "setup-git", "--hostname", "github.com"] {
                state.withLock { $0.gitUsesGH = true }
                return Self.ok
            }
            if rest.suffix(5) == ["/usr/bin/git", "config", "-z", "--get-regexp", #"^credential\..*helper$"#] { return gitHelpers() }
            return unexpected(args)
        default:
            return cli(program, rest)
        }
    }

    private func gitHelpers() -> CommandResult {
        guard state.withLock({ $0.gitUsesGH }) else { return CommandResult(status: 1, out: "", err: "") }
        let gh = commands.compactMap { command in command.args.first { $0.hasSuffix("/tools/bin/gh") } }.first ?? ""
        return CommandResult(status: 0, out: "credential.https://github.com.helper\n!'\(gh)' auth git-credential\0", err: "")
    }

    private func cli(_ program: String, _ rest: [String]) -> CommandResult {
        guard FileManager.default.isExecutableFile(atPath: program) else { return unexpected([program] + rest) }
        let tool = URL(fileURLWithPath: program).lastPathComponent
        let signedIn = state.withLock { $0.signedIn.contains(tool) }
        switch (tool, rest) {
        case ("claude", ["--version"]): return CommandResult(status: 0, out: "2.1.400 (Claude Code)\n", err: "")
        case ("codex", ["--version"]): return CommandResult(status: 0, out: "codex-cli 0.180.0\n", err: "")
        case ("gh", ["--version"]): return CommandResult(status: 0, out: "gh version 2.63.0 (2026-01-01)\n", err: "")
        case ("claude", ["auth", "status", "--json"]):
            return signedIn
                ? CommandResult(status: 0, out: #"{"loggedIn":true,"authMethod":"claude.ai"}"#, err: "")
                : CommandResult(status: 1, out: #"{"loggedIn":false}"#, err: "")
        case ("codex", ["login", "status"]):
            return signedIn ? CommandResult(status: 0, out: "", err: "Logged in using ChatGPT\n") : CommandResult(status: 1, out: "", err: "Not logged in\n")
        case ("gh", ["auth", "status", "--hostname", "github.com"]):
            return signedIn ? CommandResult(status: 0, out: "github.com\n  ✓ Logged in\n", err: "") : CommandResult(status: 1, out: "", err: "")
        default:
            return unexpected([program] + rest)
        }
    }
}

/// The sign-in windows: each follows its sign-in to the end.
private final class Windows: Sendable {
    private let tasks = Mutex<[Task<Void, Never>]>([])

    func follow(_ state: OnboardingState) {
        guard case .waitingForLogin(let session) = state else { return }
        let task = Task { for await _ in session.events {} }
        tasks.withLock { $0.append(task) }
    }

    func closed() async {
        for task in tasks.withLock({ $0 }) { await task.value }
    }
}

/// S1 to S5 on the test home with fakes: Claude Code installed and signed in, Codex from its release, the invented key
/// fixed with a copy, an offline attempt, GitHub with gh from its release, then Finish.
private func fullFakeRun(_ box: Sandbox, mac: TestModeMac) async throws -> [OnboardingState] {
    try box.mode.create()
    let onboarding = box.mode.onboarding(pieces: mac.pieces, base: box.environment)
    let windows = Windows()
    let onChange: @Sendable (OnboardingState) async -> Void = { windows.follow($0) }
    var finals: [OnboardingState] = []
    finals.append(await onboarding.connect(.agent(.claudeAgent), onChange: onChange))
    finals.append(await onboarding.connect(.agent(.codex), onChange: onChange))
    try box.mode.addInventedAPIKey()
    finals.append(await onboarding.connect(.agent(.claudeAgent), onChange: onChange))
    finals.append(await onboarding.applyFix(.agent(.claudeAgent), onChange: onChange))
    mac.setOnline(false)
    finals.append(await onboarding.connect(.github, onChange: onChange))
    mac.setOnline(true)
    finals.append(await onboarding.retry(.github, onChange: onChange))
    await windows.closed()
    try box.mode.saveOnboarding(connected: [.claudeAgent, .codex])
    return finals
}

@Suite struct OnboardingTestModeTests {
    @Test("CF-650 the fake run goes through S1 to S5 on the test home")
    func fakeRunConnects() async throws {
        let box = try Sandbox()
        defer { box.remove() }
        let mac = TestModeMac()
        let finals = try await fullFakeRun(box, mac: mac)
        #expect(mac.unexpected.isEmpty, "\(mac.unexpected)")
        #expect(finals.count == 6)
        #expect(finals[0] == .connected)
        #expect(finals[1] == .connected)
        guard case .needsFix = finals[2] else { Issue.record("expected the fix question, got \(finals[2])"); return }
        #expect(finals[3] == .connected)
        #expect(finals[4] == .problem(.offline))
        #expect(finals[5] == .connected)
        // Installed inside the test home, and found there.
        #expect(box.mode.locate(.claudeAgent) == box.mode.home.appendingPathComponent(".local/bin/claude").path)
        #expect(box.mode.locate(.codex) == appToolsDirectory(home: box.mode.home.path).appendingPathComponent("codex").path)
        // The copy of the fixed settings is inside the test home too.
        #expect(FileManager.default.fileExists(atPath: providerConfigBackupRoot(.claudeAgent, home: box.mode.home).path))
        #expect(FileManager.default.fileExists(atPath: box.mode.settingsFile.path))
        #expect(box.inside(box.mode.settingsFile.path))
    }

    @Test("CF-650 AC1 with the flag nothing outside the test home is written")
    func nothingWrittenOutside() async throws {
        let box = try Sandbox()
        defer { box.remove() }
        // The folders that hold the test home exist before the snapshot; the run itself writes only inside it.
        try FileManager.default.createDirectory(at: box.mode.root, withIntermediateDirectories: true)
        let before = box.snapshot()
        let mac = TestModeMac()
        _ = try await fullFakeRun(box, mac: mac)
        #expect(box.snapshot() == before)
        #expect(box.mode.home.path.hasPrefix(box.realHome.appendingPathComponent("Library/Caches/Cherry Flow/onboarding-test/").path))
        // Every command ran in the test home, and every path it was given under the person's home is inside it.
        #expect(!mac.commands.isEmpty)
        for command in mac.commands {
            #expect(box.inside(command.dir), "\(command.args) ran in \(command.dir)")
            for arg in command.args where arg.hasPrefix(box.realHome.path) {
                #expect(box.inside(arg), "\(command.args)")
            }
        }
        // The downloaded install script and the sign-in page's helper are made inside the test home, not the system's
        // temporary folder.
        let curl = try #require(mac.commands.first { $0.args.first == "/usr/bin/curl" })
        let script = try #require(curl.args.firstIndex(of: "-o").map { curl.args[$0 + 1] })
        #expect(box.inside(script), "\(script)")
        let claudeLogin = try #require(mac.logins.first { $0.args.first?.hasSuffix("/claude") == true })
        let browser = try #require(claudeLogin.environment["BROWSER"])
        #expect(box.inside(browser), "\(browser)")
    }

    @Test("CF-650 AC2 the person's Claude, Codex, gh and git settings stay the same")
    func realSettingsUntouched() async throws {
        let box = try Sandbox()
        defer { box.remove() }
        let watched = [".claude", ".claude.json", ".codex", ".config/gh", ".gitconfig"]
        func read() -> [String: String] {
            box.snapshot().filter { key, _ in watched.contains { key == "/" + $0 || key.hasPrefix("/" + $0 + "/") } }
        }
        let before = read()
        #expect(before.count >= 8)
        let mac = TestModeMac()
        _ = try await fullFakeRun(box, mac: mac)
        #expect(read() == before)
        // The test home holds its own copies instead.
        #expect(FileManager.default.fileExists(atPath: box.mode.home.appendingPathComponent(".claude/settings.json").path))
        #expect(FileManager.default.fileExists(atPath: box.mode.home.appendingPathComponent(".codex/config.toml").path))
    }

    @Test("CF-650 AC3 the CLIs installed on the Mac are not found in test mode")
    func installedCLIsNotFound() async throws {
        let box = try Sandbox()
        defer { box.remove() }
        try box.mode.create()
        for provider in AgentProvider.allCases { #expect(box.mode.locate(provider) == nil, "\(provider)") }
        let roots = box.mode.toolRoots
        #expect(roots == [
            appToolsDirectory(home: box.mode.home.path).path,
            box.mode.home.appendingPathComponent(".local/bin").path,
            "/usr/bin",
        ])
        for name in ["claude", "codex", "gh", "node", "brew", "agy"] {
            #expect(ToolPaths.locate(name, in: roots) == nil, "\(name)")
        }
        // The children's PATH holds the same folders and the system's: never Homebrew, /usr/local or the person's PATH.
        let path = try #require(box.mode.environment(base: box.environment)["PATH"])
        let folders = path.split(separator: ":").map(String.init)
        #expect(!folders.contains(box.outside.path))
        #expect(!folders.contains("/opt/homebrew/bin"))
        #expect(!folders.contains("/usr/local/bin"))
        #expect(!folders.contains(box.realHome.appendingPathComponent(".local/bin").path))
        #expect(folders.contains("/usr/bin"))
        // An agent's own environment keeps that PATH.
        let agent = agentChildEnvironment(base: box.mode.environment(base: box.environment), provider: .codex)
        #expect(agent["PATH"] == path)
        // The onboarding sees nothing installed.
        let mac = TestModeMac()
        let onboarding = box.mode.onboarding(pieces: mac.pieces, base: box.environment)
        #expect(onboarding.inspect(.agent(.claudeAgent)) == .notFound)
        #expect(onboarding.inspect(.agent(.codex)) == .notFound)
        #expect(mac.unexpected.isEmpty)
    }

    @Test("CF-650 AC4 child processes get the test home and no key or token")
    func childEnvironmentHasNoSecrets() async throws {
        let box = try Sandbox()
        defer { box.remove() }
        let environment = box.mode.environment(base: box.environment)
        expectClean(environment, box)
        let mac = TestModeMac()
        _ = try await fullFakeRun(box, mac: mac)
        #expect(!mac.logins.isEmpty)
        for command in mac.commands { expectClean(command.environment, box, "\(command.args)") }
        for login in mac.logins { expectClean(login.environment, box, "\(login.args)") }
    }

    private func expectClean(_ environment: [String: String], _ box: Sandbox, _ context: String = "") {
        for (name, value) in environment {
            let upper = name.uppercased()
            for word in ["TOKEN", "KEY", "SECRET", "PASSWORD", "AUTH", "CREDENTIAL"] {
                #expect(!upper.contains(word), "\(context): \(name)")
            }
            for secret in inventedSecrets.values { #expect(!value.contains(secret), "\(context): \(name)") }
        }
        for name in ["HOME", "CLAUDE_CONFIG_DIR", "CODEX_HOME", "GH_CONFIG_DIR", "XDG_CONFIG_HOME", "GIT_CONFIG_GLOBAL", "TMPDIR"] {
            let value = environment[name]
            #expect(value.map(box.inside) == true, "\(context): \(name) = \(value ?? "nil")")
        }
    }

    @Test("CF-650 AC5 Delete test data refuses a folder outside onboarding-test")
    func deleteRefusesOutside() throws {
        let box = try Sandbox()
        defer { box.remove() }
        try box.mode.create()
        let root = box.mode.root
        let refused: [URL] = [
            box.realHome.appendingPathComponent(".claude"),
            box.realHome,
            root,
            root.appendingPathComponent("../onboarding-other"),
            root.appendingPathComponent("run-650/.."),
            root.appendingPathComponent("missing-run"),
            box.mode.home.appendingPathComponent(".config"),
        ]
        for run in refused {
            #expect(throws: (any Error).self, "\(run.path)") { try deleteOnboardingTestRun(run, root: root) }
        }
        // A link inside onboarding-test that leads outside is refused, and its target stays.
        let link = root.appendingPathComponent("linked-run")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: box.realHome.appendingPathComponent(".codex"))
        #expect(throws: (any Error).self) { try deleteOnboardingTestRun(link, root: root) }
        // A root that is not named onboarding-test is refused too.
        #expect(throws: (any Error).self) { try deleteOnboardingTestRun(box.realHome.appendingPathComponent(".codex"), root: box.realHome) }
        #expect(FileManager.default.fileExists(atPath: box.realHome.appendingPathComponent(".codex/config.toml").path))
        #expect(FileManager.default.fileExists(atPath: box.realHome.appendingPathComponent(".claude/settings.json").path))
        #expect(FileManager.default.fileExists(atPath: box.mode.home.path))
        // The run's own folder goes, and only it.
        try box.mode.deleteTestData()
        #expect(!FileManager.default.fileExists(atPath: box.mode.home.path))
        #expect(FileManager.default.fileExists(atPath: root.path))
        #expect(box.snapshot().keys.contains("/.codex/config.toml"))
    }

    @Test("CF-650 AC6 without the flag nothing changes")
    func withoutTheFlag() throws {
        #expect(OnboardingTestMode.flag == "--onboarding-test")
        #expect(!OnboardingTestMode.requested(["CherryFlow"]))
        #expect(!OnboardingTestMode.requested(["CherryFlow", "--onboarding"]))
        #expect(!OnboardingTestMode.requested(["CherryFlow", "--l10n-probe", "--sample"]))
        #expect(OnboardingTestMode.requested(["CherryFlow", "--onboarding-test"]))
        // The normal agent environment still searches Homebrew and the PATH, and keeps the person's settings folders.
        let base = ["HOME": "/Users/invented", "PATH": "/custom/bin", "CODEX_HOME": "/Users/invented/.codex", "LANG": "en_US.UTF-8"]
        let agent = agentChildEnvironment(base: base, provider: .codex)
        let folders = agent["PATH"]?.split(separator: ":").map(String.init) ?? []
        #expect(folders.contains("/opt/homebrew/bin"))
        #expect(folders.contains("/custom/bin"))
        #expect(agent["CODEX_HOME"] == "/Users/invented/.codex")
        #expect(agent["HOME"] == "/Users/invented")
        // Sign-ins keep the system's temporary folder, and GitHub keeps the app's own environment.
        #expect(LoginTools(path: { _ in nil }).scratch == nil)
        #expect(GitHubSetup(home: "/Users/invented").environment == ProcessInfo.processInfo.environment)
        // gh's normal sign-in keeps its credential store.
        #expect(GitHubOnboarding.loginSource()?.arguments == GitHubOnboarding.loginArguments)
        #expect(!GitHubOnboarding.loginArguments.contains("--insecure-storage"))
        // Every provider stays available: Antigravity still asks for its terms first.
        let onboarding = Onboarding(
            runner: { _ in ProcessRunner(environment: [:]) }, locate: { _ in nil }, connectivity: TestModeMac(),
            setup: { _, _ in .failure(.installFailed) }, login: { _, _ in LoginSession(events: AsyncStream { $0.finish() }) {} },
            home: URL(fileURLWithPath: "/nonexistent-cf-650")
        )
        #expect(onboarding.inspect(.agent(.antigravity)) == .needsConsent)
        #expect(onboarding.inspect(.agent(.claudeAgent)) == .notFound)
    }

    @Test("CF-650 Antigravity has no file option for its sign-in, so it is not available and never starts")
    func antigravityNotAvailable() async throws {
        let box = try Sandbox()
        defer { box.remove() }
        try box.mode.create()
        let mac = TestModeMac()
        let onboarding = box.mode.onboarding(pieces: mac.pieces, base: box.environment)
        #expect(onboarding.inspect(.agent(.antigravity), allowsAntigravity: true) == .notAvailableInTestMode)
        let final = await onboarding.connect(.agent(.antigravity), allowsAntigravity: true) { _ in }
        #expect(final == .notAvailableInTestMode)
        #expect(mac.commands.isEmpty)
        #expect(mac.logins.isEmpty)
    }

    @Test("CF-650 a CLI that reads a sign-in the test home never made is not available, and no sign-in starts")
    func signInFromOutsideStops() async throws {
        let box = try Sandbox()
        defer { box.remove() }
        try box.mode.create()
        let mac = TestModeMac()
        mac.signedInElsewhere("claude")
        let onboarding = box.mode.onboarding(pieces: mac.pieces, base: box.environment)
        let final = await onboarding.connect(.agent(.claudeAgent)) { _ in }
        #expect(final == .notAvailableInTestMode)
        #expect(mac.logins.isEmpty)
        #expect(onboarding.inspect(.agent(.claudeAgent)) == .notAvailableInTestMode)
        // gh too.
        mac.signedInElsewhere("gh")
        let github = await onboarding.connect(.github) { _ in }
        #expect(github == .notAvailableInTestMode)
        #expect(mac.logins.isEmpty)
        #expect(!mac.commands.contains { $0.args.contains("setup-git") })
    }

    @Test("CF-650 each CLI keeps its sign-in in a file inside the test home")
    func fileBasedSignIns() async throws {
        let box = try Sandbox()
        defer { box.remove() }
        let mac = TestModeMac()
        _ = try await fullFakeRun(box, mac: mac)
        // Codex: its own file option, in the test home's config.
        let config = try String(contentsOf: box.mode.home.appendingPathComponent(".codex/config.toml"), encoding: .utf8)
        #expect(config.contains(#"cli_auth_credentials_store = "file""#))
        // gh: its own plain-file option.
        let gh = try #require(mac.logins.first { $0.args.first?.hasSuffix("/gh") == true })
        #expect(gh.args.contains("--insecure-storage"))
        #expect(Array(gh.args.dropFirst().prefix(GitHubOnboarding.loginArguments.count)) == GitHubOnboarding.loginArguments)
        // Claude Code: its settings folder, and with it the name of its sign-in, belong to the test home.
        let claude = try #require(mac.logins.first { $0.args.first?.hasSuffix("/claude") == true })
        #expect(claude.environment["CLAUDE_CONFIG_DIR"] == box.mode.home.appendingPathComponent(".claude").path)
    }

    @Test("CF-650 the invented key for S3 is found and asked about")
    func inventedKey() throws {
        let box = try Sandbox()
        defer { box.remove() }
        try box.mode.create()
        let file = try box.mode.addInventedAPIKey()
        #expect(box.inside(file.path))
        let issues = configIssues(.claudeAgent, home: box.mode.home)
        #expect(issues == [.jsonKey(.claudeAgent, file: file, path: ["env", "ANTHROPIC_API_KEY"])])
        // A second click keeps one key and the settings already there.
        try Data(#"{"theme":"light","env":{"ANTHROPIC_API_KEY":"x"}}"#.utf8).write(to: file)
        try box.mode.addInventedAPIKey()
        let object = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        #expect(object["theme"] as? String == "light")
        #expect(configIssues(.claudeAgent, home: box.mode.home).count == 1)
    }

    @Test("CF-650 Copy result has the commit, the five results and the last message, never a token, code or e-mail")
    func copyResult() {
        let report = onboardingTestReport(
            commit: "abc1234",
            results: [.s1: .passed, .s2: .failed, .s4: .passed],
            lastMessage: "Signed in as person@example.com with code 1A2B-3C4D and gho_inventedTokenValue1234567890 at https://example.com/cb?code=secretcode"
        )
        let lines = report.split(separator: "\n").map(String.init)
        #expect(lines.contains("Commit: abc1234"))
        #expect(lines.contains("S1: Passed"))
        #expect(lines.contains("S2: Failed"))
        #expect(lines.contains("S3: Not run"))
        #expect(lines.contains("S4: Passed"))
        #expect(lines.contains("S5: Not run"))
        #expect(!report.contains("person@example.com"))
        #expect(!report.contains("1A2B-3C4D"))
        #expect(!report.contains("gho_inventedTokenValue1234567890"))
        #expect(!report.contains("secretcode"))
        #expect(report.contains("Last message:"))
        #expect(onboardingTestReport(commit: nil, results: [:], lastMessage: nil).contains("Commit: unknown"))
    }

    @Test("CF-650 a run folder is new each time and only this user can open it")
    func runFolder() throws {
        let box = try Sandbox()
        defer { box.remove() }
        try box.mode.create()
        let mode = try #require((try? FileManager.default.attributesOfItem(atPath: box.mode.home.path))?[.posixPermissions] as? NSNumber)
        #expect(mode.intValue == 0o700)
        // The same run twice is refused: a test home is never reused.
        #expect(throws: (any Error).self) { try box.mode.create() }
        let a = OnboardingTestMode.runName(now: Date(timeIntervalSince1970: 0))
        let b = OnboardingTestMode.runName(now: Date(timeIntervalSince1970: 0))
        #expect(a != b)
        #expect(!a.contains("/") && !a.contains(".."))
    }
}

// CF-650 AC7: the test mode's own screen reads every text from its OnboardingTest table, in English and pt-BR.
@Suite struct OnboardingTestModeLocalizationTests {
    static let file = "Sources/CherryFlow/OnboardingTestApp.swift"

    static func strings(_ table: String) throws -> [String: Any] {
        let url = packageRoot.appendingPathComponent("Sources/CherryFlow/Resources/\(table).xcstrings")
        let root = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        return root?["strings"] as? [String: Any] ?? [:]
    }

    @Test("CF-650 AC7 the test mode screen has no bare text") func noBareText() throws {
        let lines = try sourceLines(Self.file)
        let bare = unlocalizedLiterals(in: lines)
        #expect(bare == [], "\(bare.joined(separator: "\n"))")
        let english = untranslatedSentences(in: lines, allow: "OnboardingTest")
        #expect(english == [], "\(english.joined(separator: "\n"))")
    }

    @Test("CF-650 AC7 every new key has en and pt-BR") func keysTranslated() throws {
        let catalog = try Self.strings("OnboardingTest")
        let text = try sourceLines(Self.file).joined(separator: "\n")
        var keys: Set<String> = []
        for m in text.matches(of: /(?:Text\(|String\(localized: )"((?:[^"\\]|\\.)*)",\s*(?:tableName|table): "OnboardingTest"/) {
            keys.insert(String(m.1).replacing(/\\\([^)]*\)/, with: "%@"))
        }
        #expect(keys.count >= 18)
        for key in keys {
            let entry = catalog[key]
            #expect(entry != nil, "\(key) is not in the catalog")
            for language in ["en", "pt-BR"] {
                let value = plainValue(entry, language)
                #expect(value?.isEmpty == false, "\(key) has no \(language)")
                if language == "pt-BR" { #expect(value != key, "\(key) is not translated") }
            }
        }
        // The state every provider button can show in test mode.
        let onboarding = try Self.strings("Onboarding")
        #expect(plainValue(onboarding["Not available in test mode"], "pt-BR") == "Indisponível no modo de teste")
        #expect(plainValue(onboarding["Not available in test mode"], "en") == "Not available in test mode")
    }
}
