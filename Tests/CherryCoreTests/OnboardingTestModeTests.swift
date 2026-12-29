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
        var appleTools = true
    }
    private let state = Mutex(State())
    private let real = ProcessRunner(environment: ["PATH": "/usr/bin:/bin"])
    let clock = InstantClock()

    var commands: [Command] { state.withLock { $0.commands } }
    var logins: [Command] { state.withLock { $0.logins } }
    var unexpected: [[String]] { state.withLock { $0.unexpected } }
    func setOnline(_ online: Bool) { state.withLock { $0.online = online } }
    func setAppleTools(_ installed: Bool) { state.withLock { $0.appleTools = installed } }
    /// A sign-in the CLI would find somewhere the test home does not hold, such as a real Keychain item.
    func signedInElsewhere(_ tool: String) { state.withLock { _ = $0.signedIn.insert(tool) } }

    var pieces: OnboardingTestPieces {
        OnboardingTestPieces(
            agentRunner: { [self] _, environment in Recorder(mac: self, environment: environment) },
            runner: { [self] environment in Recorder(mac: self, environment: environment) },
            downloader: self,
            connectivity: self,
            loginProcess: { [self] _ in Login(mac: self) },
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
            }
            switch tool {
            case "gh":
                continuation.yield("! First copy your one-time code: 1A2B-3C4D")
                continuation.yield("Open this URL to continue in your web browser: https://github.com/login/device")
            case "codex":
                // Codex's device flow, colours and all, as it prints without a terminal.
                continuation.yield("Follow these steps to sign in with ChatGPT using device code authorization:")
                continuation.yield("1. Open this link in your browser and sign in to your account")
                continuation.yield("   \u{1B}[94mhttps://auth.openai.com/codex/device\u{1B}[0m")
                continuation.yield("2. Enter this one-time code \u{1B}[90m(expires in 15 minutes)\u{1B}[0m")
                continuation.yield("   \u{1B}[94mABC1-2DEF3\u{1B}[0m")
            default: break
            }
            // The person signs in on the page a moment later.
            Task { [self] in
                try? await Task.sleep(for: .milliseconds(40))
                mac.state.withLock { _ = $0.signedIn.insert(tool) }
                finish(exit: 0)
            }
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
            // `cp`, not `copyItem`: on Linux that one fails when it cannot keep the group of the checked-out files.
            return real.run(["/bin/cp", "-R", fixtures.appendingPathComponent(folder).path, args[args.count - 1]], in: dir)
        case "/usr/bin/codesign": return Self.ok
        case "/usr/bin/xattr": return rest.first == "-p" ? CommandResult(status: 1, out: "", err: "") : Self.ok
        case "/usr/bin/xcode-select":
            guard rest == ["-p"] else { return unexpected(args) }
            return state.withLock({ $0.appleTools }) ? CommandResult(status: 0, out: "/Library/Developer/CommandLineTools\n", err: "") : CommandResult(status: 2, out: "", err: "")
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

    private func lastEnvironment() -> [String: String] { commands.last?.environment ?? [:] }

    /// Codex reads a key from its auth.json in the CODEX_HOME it runs with.
    private func usesKey() -> Bool {
        guard let home = lastEnvironment()["CODEX_HOME"],
              let data = FileManager.default.contents(atPath: home + "/auth.json"),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return false }
        return object["OPENAI_API_KEY"] is String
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
            if usesKey() { return CommandResult(status: 0, out: "", err: "Logged in using an API key\n") }
            return signedIn ? CommandResult(status: 0, out: "", err: "Logged in using ChatGPT\n") : CommandResult(status: 1, out: "", err: "Not logged in\n")
        case ("codex", ["logout"]):
            if let home = lastEnvironment()["CODEX_HOME"] { try? FileManager.default.removeItem(atPath: home + "/auth.json") }
            state.withLock { _ = $0.signedIn.remove("codex") }
            return Self.ok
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
    private let seen = Mutex<[LoginEvent]>([])
    var events: [LoginEvent] { seen.withLock { $0 } }

    func follow(_ state: OnboardingState) {
        guard case .waitingForLogin(let session) = state else { return }
        let task = Task { [self] in for await event in session.events { seen.withLock { $0.append(event) } } }
        tasks.withLock { $0.append(task) }
    }

    func closed() async {
        for task in tasks.withLock({ $0 }) { await task.value }
    }
}

/// S1 to S5 on the test home with fakes: Claude Code not offered, Codex from its release with the device sign-in, the
/// invented key fixed with a copy, an offline attempt, GitHub with gh from its release, then Finish.
private func fullFakeRun(_ box: Sandbox, mac: TestModeMac, windows: Windows = Windows()) async throws -> [OnboardingState] {
    try box.mode.create()
    let onboarding = box.mode.onboarding(pieces: mac.pieces, base: box.environment)
    let onChange: @Sendable (OnboardingState) async -> Void = { windows.follow($0) }
    var finals: [OnboardingState] = []
    finals.append(await onboarding.connect(.agent(.claudeAgent), onChange: onChange))
    finals.append(await onboarding.connect(.agent(.codex), onChange: onChange))
    await windows.closed()
    try box.mode.addInventedAPIKey()
    finals.append(await onboarding.connect(.agent(.codex), onChange: onChange))
    finals.append(await onboarding.applyFix(.agent(.codex), onChange: onChange))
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
        #expect(finals[0] == .notAvailableInTestMode)
        #expect(finals[1] == .connected)
        guard case .needsFix(let issues) = finals[2] else { Issue.record("expected the fix question, got \(finals[2])"); return }
        #expect(issues.contains(.loginUsesKey(.codex)))
        #expect(finals[3] == .connected)
        #expect(finals[4] == .problem(.offline))
        #expect(finals[5] == .connected)
        // Installed inside the test home, and found there.
        #expect(box.mode.locate(.codex) == appToolsDirectory(home: box.mode.home.path).appendingPathComponent("codex").path)
        // The copy of the fixed settings is inside the test home too, and the invented key is gone.
        #expect(FileManager.default.fileExists(atPath: providerConfigBackupRoot(.codex, home: box.mode.home).path))
        #expect(configIssues(.codex, home: box.mode.home).isEmpty)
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
        // Every sign-in ran with the test home, and none was handed a program outside it.
        #expect(mac.logins.count == 3)
        for login in mac.logins {
            #expect(box.inside(login.args[0]), "\(login.args)")
            if let browser = login.environment["BROWSER"] { #expect(box.inside(browser), "\(browser)") }
        }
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
        #expect(FileManager.default.fileExists(atPath: providerConfigBackupRoot(.codex, home: box.mode.home).path))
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

    @Test("CF-650 F4 Claude Code and Antigravity have no file option for their sign-in, so nothing of theirs runs")
    func keychainProvidersNotAvailable() async throws {
        let box = try Sandbox()
        defer { box.remove() }
        try box.mode.create()
        let mac = TestModeMac()
        let onboarding = box.mode.onboarding(pieces: mac.pieces, base: box.environment)
        for provider in [AgentProvider.claudeAgent, .antigravity] {
            #expect(onboarding.inspect(.agent(provider), allowsAntigravity: true) == .notAvailableInTestMode)
            #expect(await onboarding.connect(.agent(provider), allowsAntigravity: true) { _ in } == .notAvailableInTestMode)
            #expect(await onboarding.applyFix(.agent(provider), allowsAntigravity: true) { _ in } == .notAvailableInTestMode)
            #expect(await onboarding.retry(.agent(provider), allowsAntigravity: true) { _ in } == .notAvailableInTestMode)
        }
        // Not even the install or a status check: no command at all, so no credential is ever looked for.
        #expect(mac.commands.isEmpty)
        #expect(mac.logins.isEmpty)
    }

    @Test("CF-650 a CLI that reads a sign-in the test home never made is not available, and no sign-in starts")
    func signInFromOutsideStops() async throws {
        let box = try Sandbox()
        defer { box.remove() }
        try box.mode.create()
        let mac = TestModeMac()
        mac.signedInElsewhere("codex")
        let onboarding = box.mode.onboarding(pieces: mac.pieces, base: box.environment)
        let final = await onboarding.connect(.agent(.codex)) { _ in }
        #expect(final == .notAvailableInTestMode)
        #expect(mac.logins.isEmpty)
        #expect(onboarding.inspect(.agent(.codex)) == .notAvailableInTestMode)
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
        // Codex signs in with its device flow: no browser of the Mac's own, the page and code go to the app's window.
        let codex = try #require(mac.logins.first { $0.args.first?.hasSuffix("/codex") == true })
        #expect(Array(codex.args.dropFirst()) == ["login", "--device-auth"])
        // Claude Code never runs.
        #expect(!mac.commands.contains { $0.args.first?.hasSuffix("/claude") == true })
    }

    @Test("CF-650 the invented key for S3 goes to Codex in the test home and is asked about")
    func inventedKey() throws {
        let box = try Sandbox()
        defer { box.remove() }
        try box.mode.create()
        let file = try box.mode.addInventedAPIKey()
        #expect(file == box.mode.home.appendingPathComponent(".codex/auth.json"))
        let issues = configIssues(.codex, home: box.mode.home)
        #expect(issues == [.jsonKey(.codex, file: file, path: ["OPENAI_API_KEY"])])
        // A second click keeps one key and what the file already held.
        try Data(#"{"tokens":{"invented":"x"},"OPENAI_API_KEY":null}"#.utf8).write(to: file)
        try box.mode.addInventedAPIKey()
        let object = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        #expect(object["tokens"] != nil)
        #expect(configIssues(.codex, home: box.mode.home).count == 1)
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
        // F7: the build's full commit stays whole; anything else in its place is not shown.
        let sha = "74cdcfb3fac50d06da79fc66da6a9ee00ae1d9d4"
        #expect(onboardingTestReport(commit: sha, results: [:], lastMessage: nil).contains("Commit: \(sha)"))
        #expect(onboardingTestReport(commit: "person@example.com", results: [:], lastMessage: nil).contains("Commit: unknown"))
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

// CF-650 round 1: the verifier's findings, each reproduced before its fix.
@Suite struct OnboardingTestModeFindingsTests {
    /// A second folder named onboarding-test elsewhere, holding a folder with the run's name.
    private func decoy(_ box: Sandbox) throws -> (root: URL, run: URL) {
        let root = box.base.appendingPathComponent("elsewhere/onboarding-test", isDirectory: true)
        let run = root.appendingPathComponent(box.mode.home.lastPathComponent, isDirectory: true)
        try FileManager.default.createDirectory(at: run, withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: run.appendingPathComponent("keep.txt"))
        return (root, run)
    }

    @Test("CF-650 F1 a test root that is a link elsewhere is refused before anything is made")
    func linkedRootRefusedAtCreate() throws {
        let box = try Sandbox()
        defer { box.remove() }
        let other = try decoy(box)
        try FileManager.default.removeItem(at: other.run)
        try FileManager.default.createDirectory(at: box.mode.root.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: box.mode.root, withDestinationURL: other.root)
        #expect(throws: (any Error).self) { try box.mode.create() }
        #expect(!FileManager.default.fileExists(atPath: other.run.path))
        // A link higher up, on the folder that holds onboarding-test, is refused too.
        let box2 = try Sandbox()
        defer { box2.remove() }
        let caches = box2.mode.root.deletingLastPathComponent()
        let target = box2.base.appendingPathComponent("elsewhere-caches", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: caches.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: caches, withDestinationURL: target)
        #expect(throws: (any Error).self) { try box2.mode.create() }
        #expect(!FileManager.default.fileExists(atPath: target.appendingPathComponent("onboarding-test").path))
    }

    @Test("CF-650 F1 Delete test data refuses when the root was swapped for a link after the run was made")
    func swappedRootRefusedAtDelete() throws {
        let box = try Sandbox()
        defer { box.remove() }
        try box.mode.create()
        let other = try decoy(box)
        // The real run moves aside; onboarding-test now leads to the other folder, which has a run of the same name.
        let aside = box.base.appendingPathComponent("aside", isDirectory: true)
        try FileManager.default.moveItem(at: box.mode.root, to: aside)
        try FileManager.default.createSymbolicLink(at: box.mode.root, withDestinationURL: other.root)
        #expect(throws: (any Error).self) { try box.mode.deleteTestData() }
        #expect(FileManager.default.fileExists(atPath: other.run.appendingPathComponent("keep.txt").path))
        // The generic delete refuses a linked root as well.
        #expect(throws: (any Error).self) { try deleteOnboardingTestRun(box.mode.home, root: box.mode.root) }
        #expect(FileManager.default.fileExists(atPath: other.run.appendingPathComponent("keep.txt").path))
    }

    @Test("CF-650 F1 Delete test data refuses a run folder that is not the one this run made")
    func replacedRunRefused() throws {
        let box = try Sandbox()
        defer { box.remove() }
        try box.mode.create()
        // Moved aside, not deleted: Linux gives a deleted folder's inode to the next one.
        try FileManager.default.moveItem(at: box.mode.home, to: box.base.appendingPathComponent("first-run", isDirectory: true))
        try FileManager.default.createDirectory(at: box.mode.home, withIntermediateDirectories: false)
        try Data("other".utf8).write(to: box.mode.home.appendingPathComponent("other.txt"))
        #expect(throws: (any Error).self) { try box.mode.deleteTestData() }
        #expect(FileManager.default.fileExists(atPath: box.mode.home.appendingPathComponent("other.txt").path))
    }

    #if os(macOS) || os(Linux)
    @Test("CF-650 F2 a live sign-in process runs in the folder it is given, not the app's")
    func liveLoginWorkingFolder() async throws {
        let box = try Sandbox()
        defer { box.remove() }
        try box.mode.create()
        let process = OnboardingTestPieces.live.loginProcess(box.mode.home)
        var lines: [String] = []
        for await line in process.start(["/bin/pwd", "-P"], environment: ["PATH": "/usr/bin:/bin"]) { lines.append(line) }
        let expected = try #require(canonicalPath(box.mode.home.path))
        #expect(lines.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.contains(expected), "\(lines)")
        // Without a folder, the normal sign-in keeps the app's own.
        #expect(LiveLoginProcess().directory == nil)
    }
    #endif

    @Test("CF-650 F3 without the Mac's git, GitHub is not offered and Apple's installer is never asked for")
    func githubWithoutGit() async throws {
        let box = try Sandbox()
        defer { box.remove() }
        try box.mode.create()
        let mac = TestModeMac()
        mac.setAppleTools(false)
        let onboarding = box.mode.onboarding(pieces: mac.pieces, base: box.environment)
        #expect(onboarding.inspect(.github) == .notAvailableInTestMode)
        #expect(await onboarding.connect(.github) { _ in } == .notAvailableInTestMode)
        #expect(!mac.commands.contains { $0.args.contains("--install") })
        #expect(mac.logins.isEmpty)
        // The setup itself refuses to open Apple's installer in test mode.
        let setup = GitHubSetup(home: box.mode.home.path, roots: box.mode.toolRoots, runner: TestModeMac.Recorder(mac: mac, environment: [:]),
                                installsAppleTools: false)
        let ensured = await setup.ensureGit()
        guard case .failure(.appleToolsNotInstalled) = ensured else { Issue.record("expected no Apple tools, got \(ensured)"); return }
        #expect(!mac.commands.contains { $0.args.contains("--install") })
    }

    @Test("CF-650 F5 Codex shows its device page and code in the app's window, never the Mac's browser")
    func codexDeviceSignIn() async throws {
        let box = try Sandbox()
        defer { box.remove() }
        let mac = TestModeMac()
        let windows = Windows()
        _ = try await fullFakeRun(box, mac: mac, windows: windows)
        #expect(windows.events.contains(.deviceCode("ABC1-2DEF3", URL(string: "https://auth.openai.com/codex/device")!)))
        #expect(!windows.events.contains { if case .open = $0 { return true } else { return false } })
        let source = try #require(OnboardingTestMode.codexLoginSource())
        #expect(source.arguments == ["login", "--device-auth"])
        #expect(!source.opensSystemBrowser)
        #expect(source.urlCapture == .deviceCode)
        #expect(loginWindowAllows(URL(string: "https://auth.openai.com/codex/device")!, for: .agent(.codex), page: URL(string: "https://auth.openai.com/codex/device")!))
        // GitHub's codes still read the same.
        #expect(deviceCode(in: "! First copy your one-time code: 1A2B-3C4D") == "1A2B-3C4D")
        // The code panel names the sign-in page, not GitHub's, for Codex.
        #expect(deviceCodeLines(code: "ABC1-2DEF3", for: .agent(.codex)).instruction == "Type this code on the sign-in page")
        #expect(deviceCodeLines(code: "1A2B-3C4D", for: .github) == deviceCodeLines(code: "1A2B-3C4D"))
    }

    @Test("CF-650 F6 Delete test data waits for work still running, which then cannot bring the run back")
    func deleteWaitsForWork() async throws {
        let box = try Sandbox()
        defer { box.remove() }
        try box.mode.create()
        let home = box.mode.home
        // A cancelled install that still writes into the run a moment later.
        let late = Task.detached {
            try? await Task.sleep(for: .milliseconds(150))
            try? FileManager.default.createDirectory(at: home.appendingPathComponent(".local/bin"), withIntermediateDirectories: true)
        }
        try await box.mode.deleteTestData { await late.value }
        try await Task.sleep(for: .milliseconds(200))
        #expect(!FileManager.default.fileExists(atPath: home.path))
    }

    @Test("CF-650 F7 the last message is the latest one shown, so a retry that worked replaces an earlier problem")
    func latestMessage() {
        var log = OnboardingTestMessages()
        log.record(.problem(.offline), for: .github)
        #expect(log.last == "GitHub: " + OnboardingProblem.offline.message)
        log.record(.installing, for: .github)
        log.record(.connected, for: .github)
        #expect(log.last == "GitHub: Connected")
        log.record(.notAvailableInTestMode, for: .agent(.claudeAgent))
        #expect(log.last == "Claude Code: Not available in test mode")
    }

    @Test("CF-650 F8 S5 asks only for what this mode shows: no repo list")
    func s5Label() throws {
        let url = packageRoot.appendingPathComponent("Sources/CherryFlow/Resources/OnboardingTest.xcstrings")
        let strings = (try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])?["strings"] as? [String: Any] ?? [:]
        for (key, entry) in strings {
            for language in ["en", "pt-BR"] {
                let value = (plainValue(entry, language) ?? "").lowercased()
                #expect(!value.contains("repo"), "\(language) \(key)")
            }
        }
        #expect(plainValue(strings["GitHub from nothing"], "pt-BR") == "GitHub do zero")
    }
}

// CF-650 round 2: the findings still open, each reproduced before its fix.
@Suite struct OnboardingTestModeRound2Tests {
    /// Moves the real onboarding-test aside and puts a link to `elsewhere` in its place.
    private static func swap(_ root: URL, to elsewhere: URL, aside: URL) {
        try? FileManager.default.moveItem(at: root, to: aside)
        try? FileManager.default.createSymbolicLink(at: root, withDestinationURL: elsewhere)
    }

    @Test("CF-650 F1 a root swapped for a link after the checks cannot send the new test home elsewhere")
    func rootSwappedDuringCreate() throws {
        let box = try Sandbox()
        defer { box.remove() }
        let elsewhere = box.base.appendingPathComponent("elsewhere/onboarding-test", isDirectory: true)
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        var mode = box.mode
        let root = mode.root, aside = box.base.appendingPathComponent("aside", isDirectory: true)
        mode.racing = { Self.swap(root, to: elsewhere, aside: aside) }
        _ = try? mode.create()
        let made = (try? FileManager.default.contentsOfDirectory(atPath: elsewhere.path)) ?? []
        #expect(made.isEmpty, "\(made)")
    }

    @Test("CF-650 F1 a root swapped for a link after the checks cannot send Delete test data elsewhere")
    func rootSwappedDuringDelete() throws {
        let box = try Sandbox()
        defer { box.remove() }
        var mode = box.mode
        try mode.create()
        let elsewhere = box.base.appendingPathComponent("elsewhere/onboarding-test", isDirectory: true)
        let decoyRun = elsewhere.appendingPathComponent(mode.home.lastPathComponent, isDirectory: true)
        try FileManager.default.createDirectory(at: decoyRun, withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: decoyRun.appendingPathComponent("keep.txt"))
        let root = mode.root, aside = box.base.appendingPathComponent("aside", isDirectory: true)
        mode.racing = { Self.swap(root, to: elsewhere, aside: aside) }
        _ = try? mode.deleteTestData()
        #expect(FileManager.default.fileExists(atPath: decoyRun.appendingPathComponent("keep.txt").path))
    }

    @Test("CF-650 F1 a run replaced by another folder after the identity check is never removed in its place")
    func runReplacedAfterCheck() throws {
        let box = try Sandbox()
        defer { box.remove() }
        var mode = box.mode
        try mode.create()
        let home = mode.home, aside = box.base.appendingPathComponent("aside-run", isDirectory: true)
        // The checked run moves away and an empty folder takes its name.
        mode.racing = {
            try? FileManager.default.moveItem(at: home, to: aside)
            try? FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        }
        #expect(throws: (any Error).self) { try mode.deleteTestData() }
        #expect(FileManager.default.fileExists(atPath: home.path))
    }

    #if os(macOS) || os(Linux)
    /// A real sign-in command that, once stopped, takes a moment to exit and writes into the test home on its way out.
    /// Perl sets its own handler: a shell cannot trap SIGTERM when the test runner starts it with the signal ignored.
    private final class SlowExit: LoginProcess {
        let live: LiveLoginProcess
        let home: URL
        init(directory: URL, home: URL) {
            live = LiveLoginProcess(directory: directory)
            self.home = home
        }
        var exitStatus: Int32? { live.exitStatus }
        func start(_ args: [String], environment: [String: String]) -> AsyncStream<String> {
            let script = """
            use File::Path qw(make_path);
            $SIG{TERM} = sub { select(undef, undef, undef, 0.5); make_path("$ARGV[0]/late-exit"); exit 0 };
            open(my $f, ">", "$ARGV[0]/started"); close($f);
            $| = 1;
            print "https://auth.openai.com/codex/device\nABC1-2DEF3\n";
            while (1) { select(undef, undef, undef, 0.05) }
            """
            return live.start(["/usr/bin/perl", "-e", script, home.path], environment: environment)
        }
        func write(_ text: String) { live.write(text) }
        func terminate() { live.terminate() }
        func forceStop() { live.forceStop() }
    }

    private final class Flag: Sendable {
        let on = Mutex(false)
    }

    @Test("CF-650 F6 Delete test data waits for a stopped sign-in's CLI and status check to end")
    func deleteWaitsForSignIn() async throws {
        let box = try Sandbox()
        defer { box.remove() }
        let mode = box.mode
        try mode.create()
        let home = mode.home
        let mac = TestModeMac()
        let slow = Flag()
        var pieces = mac.pieces
        pieces.loginProcess = { directory in
            slow.on.withLock { $0 = true }
            return SlowExit(directory: directory, home: home)
        }
        let agentRunner = pieces.agentRunner
        pieces.agentRunner = { provider, environment in
            SlowStatusRunnerBox.make(agentRunner(provider, environment), home: home, slow: slow)
        }
        let onboarding = mode.onboarding(pieces: pieces, base: box.environment)
        let step = Task { await onboarding.connect(.agent(.codex)) { _ in } }
        let started = home.appendingPathComponent("started")
        for _ in 0..<200 where !FileManager.default.fileExists(atPath: started.path) {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(FileManager.default.fileExists(atPath: started.path))
        // Let a status check begin while the sign-in waits.
        try await Task.sleep(for: .milliseconds(100))
        step.cancel()
        try await mode.deleteTestData { _ = await step.value }
        try await Task.sleep(for: .milliseconds(1200))
        #expect(!FileManager.default.fileExists(atPath: home.path), "\((try? FileManager.default.contentsOfDirectory(atPath: home.path)) ?? [])")
    }

    @Test("CF-650 F6 every sign-in the test mode starts, GitHub's included, is one Delete test data waits for")
    func signInsTracked() async throws {
        let box = try Sandbox()
        defer { box.remove() }
        let mac = TestModeMac()
        _ = try await fullFakeRun(box, mac: mac)
        #expect(box.mode.signInsStarted == mac.logins.count)
        #expect(mac.logins.contains { $0.args.first?.hasSuffix("/gh") == true })
    }

    /// The Codex status check, slow once the sign-in started, writing into the test home when it ends.
    private enum SlowStatusRunnerBox {
        static func make(_ inner: any CommandRunner, home: URL, slow: Flag) -> any CommandRunner {
            Forward(inner: inner, home: home, slow: slow)
        }
        struct Forward: CommandRunner {
            let inner: any CommandRunner
            let home: URL
            let slow: Flag
            func run(_ args: [String], in dir: URL) -> CommandResult {
                if Array(args.dropFirst()) == ["login", "status"], slow.on.withLock({ $0 }) {
                    Thread.sleep(forTimeInterval: 0.5)
                    try? FileManager.default.createDirectory(at: home.appendingPathComponent("late-status"), withIntermediateDirectories: true)
                }
                return inner.run(args, in: dir)
            }
        }
    }
    #endif

    @MainActor
    @Test("CF-650 F10 without the flag, a check left by a closed window never holds up a new window's step")
    func checksDoNotHoldSteps() async {
        let leftovers = OnboardingLeftovers()
        let (gate, open) = AsyncStream<Void>.makeStream()
        let check = Task { for await _ in gate {} }
        let step = Task {}
        leftovers.closed(steps: [step], checks: [check], keepsChecks: false)
        #expect(leftovers.beforeStep() == [step])
        // In test mode a check is still waited for before the test data goes, but it never holds up a step either.
        let testCheck = Task { for await _ in gate {} }
        leftovers.closed(steps: [], checks: [testCheck], keepsChecks: true)
        #expect(!leftovers.beforeStep().contains(testCheck))
        let stopped = Task { await leftovers.untilStopped() }
        try? await Task.sleep(for: .milliseconds(50))
        #expect(!leftovers.isEmpty)
        open.finish()
        await stopped.value
        #expect(leftovers.isEmpty)
    }
}
