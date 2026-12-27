import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Synchronization
import Testing
@testable import CherryCore

// CF-581: the scenarios S1 to S5 of "Onboarding de provedor simples, sem CLI", each through the app's own `Onboarding`
// on a fake Mac: a temporary home, a runner that answers the CLIs, a downloader serving an invented release, a sign-in
// process, a sign-in window and an internet switch. Archives, checksums and file moves run for real inside the home.
// The real app on a clean Mac is checked in the feature's local stage, not here.

private let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/simple-onboarding")

/// The invented token from the fixtures. A missing, unreadable or short file fails the test: no stand-in value.
private func requiredToken() throws -> String {
    let token = try String(contentsOf: fixtures.appendingPathComponent("invented-token.txt"), encoding: .utf8)
        .trimmingCharacters(in: .whitespacesAndNewlines)
    guard token.count >= 12, !token.contains(where: \.isWhitespace) else { throw FixtureProblem(file: "invented-token.txt") }
    return token
}

private struct FixtureProblem: Error {
    let file: String
}

/// The arguments each official sign-in takes, written out here and not read from the app, so a wrong command fails.
private let officialSignIn: [ManagedTool: [String]] = [
    .claude: ["auth", "login"],
    .codex: ["login"],
    .agy: ["login"],
    .gh: ["auth", "login", "--hostname", "github.com", "--web", "--git-protocol", "https"],
]

@Suite struct SimpleOnboardingEndToEndTests {
    @Test("S1 Claude do zero sem Terminal")
    func claudeFromNothing() async throws {
        let mac = try FakeMac()
        defer { mac.remove() }
        let onboarding = mac.onboarding()
        #expect(onboarding.inspect(.agent(.claudeAgent)) == .notFound)

        let final = await onboarding.connect(.agent(.claudeAgent)) { await mac.changed($0, .agent(.claudeAgent)) }
        await mac.closeWindows()
        mac.shown(final, .agent(.claudeAgent))
        #expect(final == .connected)

        // The official installer: its script downloaded over HTTPS, then run by bash. No npm, no Homebrew.
        let curl = try #require(mac.commands.first { $0.first == "/usr/bin/curl" })
        #expect(curl.last == "https://claude.ai/install.sh")
        #expect(curl.contains("=https"))
        let script = try #require(curl.firstIndex(of: "-o").map { curl[$0 + 1] })
        #expect(mac.commands.contains(["/bin/bash", script]))
        #expect(mac.installScriptsRun == 1)

        // Installing, then the sign-in page from an allowed host in the app's window, which closes on Connected.
        let states = mac.states
        try #require(states.count == 2)
        #expect(states[0] == .installing)
        guard case .waitingForLogin = states[1] else { Issue.record("expected the sign-in step, got \(states[1])"); return }
        let page = try #require(mac.pages.first)
        #expect(page.host == "claude.ai")
        #expect(loginWindowAllows(page, for: .agent(.claudeAgent), page: page))
        #expect(loginWindowKind(for: .agent(.claudeAgent)) == .authSession)
        #expect(mac.windowSteps == [.show(page), .close(.connected)])
        #expect(mac.loginCommands == [[mac.home.appendingPathComponent(".local/bin/claude").path, "auth", "login"]])
        #expect(onboarding.inspect(.agent(.claudeAgent)) == .connected)
        // The page came through the app's BROWSER program, whose every line went through the forbidden-command check.
        #expect(mac.browserHelpers == 1)

        mac.expectNothingTechnical()
    }

    @Test("S2 Codex antigo sem npm nem Homebrew")
    func oldCodexWithoutNpmOrHomebrew() async throws {
        let mac = try FakeMac()
        defer { mac.remove() }
        mac.addOutside(oldHomebrewCodex)
        let onboarding = mac.onboarding()
        // Too old to use: one click updates it.
        #expect(onboarding.inspect(.agent(.codex)) == .notFound)

        let final = await onboarding.connect(.agent(.codex)) { await mac.changed($0, .agent(.codex)) }
        await mac.closeWindows()
        mac.shown(final, .agent(.codex))
        #expect(final == .connected)

        // The invented release, its checksum checked by the real shasum, unpacked by the real tar.
        #expect(mac.downloads == [
            "https://api.github.com/repos/openai/codex/releases/latest",
            "https://github.com/openai/codex/releases/download/rust-v0.180.0/codex-package_SHA256SUMS",
            "https://github.com/openai/codex/releases/download/rust-v0.180.0/codex-package-aarch64-apple-darwin.tar.gz",
        ])
        #expect(mac.commands.contains { $0.first == "/usr/bin/shasum" })
        let codex = appToolsDirectory(home: mac.home.path).appendingPathComponent("codex")
        #expect(FileManager.default.isExecutableFile(atPath: codex.path))
        #expect(try Data(contentsOf: codex) == Data(contentsOf: fixtures.appendingPathComponent("codex-package/bin/codex")))
        // The Homebrew copy is only asked its version, never updated, moved or removed.
        let homebrew = mac.commands.filter { $0.contains(oldHomebrewCodex) }
        #expect(!homebrew.isEmpty)
        #expect(homebrew.allSatisfy { $0 == [oldHomebrewCodex, "--version"] })

        let states = mac.states
        try #require(states.count == 2)
        #expect(states[0] == .updating)
        guard case .waitingForLogin = states[1] else { Issue.record("expected the sign-in step, got \(states[1])"); return }
        let page = try #require(mac.pages.first)
        #expect(page.host == "auth.openai.com")
        #expect(loginWindowAllows(page, for: .agent(.codex), page: page))
        #expect(mac.windowSteps == [.show(page), .close(.connected)])
        #expect(mac.loginCommands == [[codex.path, "login"]])
        #expect(onboarding.inspect(.agent(.codex)) == .connected)
        // Codex's status and sign-in output carried the invented token, which the checks below must not find anywhere.
        #expect(mac.tokenFed(by: .codex) >= 2)

        mac.expectNothingTechnical()
    }

    @Test("S3 corrige com cópia")
    func fixesWithACopy() async throws {
        let mac = try FakeMac()
        defer { mac.remove() }
        let claude = try mac.installNativeClaude()
        let agy = try mac.installExecutable(".local/bin/agy")
        let claudeSettings = try mac.place("claude-settings.json", at: ".claude/settings.json")
        let agySettings = try mac.place("antigravity-settings.json", at: ".gemini/antigravity-cli/settings.json")
        let onboarding = mac.onboarding()

        // Claude Code with a key helper: one plain question, then a copy, the fix and the sign-in.
        let claudeIssue = ConfigIssue.jsonKey(.claudeAgent, file: claudeSettings, path: ["apiKeyHelper"])
        #expect(onboarding.inspect(.agent(.claudeAgent)) == .needsFix([claudeIssue]))
        let asked = await onboarding.connect(.agent(.claudeAgent)) { await mac.changed($0, .agent(.claudeAgent)) }
        mac.shown(asked, .agent(.claudeAgent))
        #expect(asked == .needsFix([claudeIssue]))
        #expect(mac.loginCommands.isEmpty)
        // At the question nothing has changed yet: same bytes, no copy.
        try expectUntouched(mac, .claudeAgent, fixture: "claude-settings.json", file: claudeSettings)
        // When the sign-in starts, the copy and the fix are already there.
        mac.checkWhenLoginStarts(.claude) {
            copiedAndFixed(mac, .claudeAgent, fixture: "claude-settings.json", file: claudeSettings, removed: "apiKeyHelper", kept: "theme")
        }
        let fixed = await onboarding.applyFix(.agent(.claudeAgent)) { await mac.changed($0, .agent(.claudeAgent)) }
        await mac.closeWindows()
        mac.shown(fixed, .agent(.claudeAgent))
        #expect(fixed == .connected)
        try expectCopyAndFix(mac, .claudeAgent, fixture: "claude-settings.json", file: claudeSettings, removed: "apiKeyHelper", kept: "theme")
        #expect(mac.loginCommands == [[claude, "auth", "login"]])
        #expect(mac.loginCheckResults(.claude) == [true])

        // Antigravity set to Gemini: optional first, then the same question and fix.
        #expect(onboarding.inspect(.agent(.antigravity)) == .needsConsent)
        let agyIssue = ConfigIssue.jsonKey(.antigravity, file: agySettings, path: ["modelProvider"])
        #expect(onboarding.inspect(.agent(.antigravity), allowsAntigravity: true) == .needsFix([agyIssue]))
        let agyAsked = await onboarding.connect(.agent(.antigravity), allowsAntigravity: true) { await mac.changed($0, .agent(.antigravity)) }
        mac.shown(agyAsked, .agent(.antigravity))
        #expect(agyAsked == .needsFix([agyIssue]))
        try expectUntouched(mac, .antigravity, fixture: "antigravity-settings.json", file: agySettings)
        mac.checkWhenLoginStarts(.agy) {
            copiedAndFixed(mac, .antigravity, fixture: "antigravity-settings.json", file: agySettings, removed: "modelProvider", kept: "theme")
        }
        let agyFixed = await onboarding.applyFix(.agent(.antigravity), allowsAntigravity: true) { await mac.changed($0, .agent(.antigravity)) }
        await mac.closeWindows()
        mac.shown(agyFixed, .agent(.antigravity))
        #expect(agyFixed == .connected)
        try expectCopyAndFix(mac, .antigravity, fixture: "antigravity-settings.json", file: agySettings, removed: "modelProvider", kept: "theme")
        #expect(mac.loginCommands == [[claude, "auth", "login"], [agy, "login"]])
        #expect(mac.loginCheckResults(.agy) == [true])

        // Each fix ran, then the sign-in window opened and closed on Connected.
        let states = mac.states
        #expect(states.filter { $0 == .fixing }.count == 2)
        #expect(mac.windowSteps.count == 4)
        #expect(mac.windowSteps.filter { $0 == .close(.connected) }.count == 2)
        mac.expectNothingTechnical()
    }

    @Test("S4 sem internet e cancelado com Tentar de novo")
    func offlineAndCancelledThenTryAgain() async throws {
        let mac = try FakeMac()
        defer { mac.remove() }
        let onboarding = mac.onboarding()

        // No internet: a plain sentence, and nothing was run or downloaded.
        mac.setOnline(false)
        let offline = await onboarding.connect(.agent(.claudeAgent)) { await mac.changed($0, .agent(.claudeAgent)) }
        mac.shown(offline, .agent(.claudeAgent))
        #expect(offline == .problem(.offline))
        #expect(mac.commands.isEmpty)
        #expect(mac.downloads.isEmpty)
        for language in ["en", "pt-BR"] {
            let message = withCoreText(try catalogHook(language)) { OnboardingProblem.offline.message }
            #expect(technicalWords(in: message) == [], "\(language): \(message)")
        }

        // Back online, Try again goes all the way.
        mac.setOnline(true)
        let retried = await onboarding.retry(.agent(.claudeAgent)) { await mac.changed($0, .agent(.claudeAgent)) }
        await mac.closeWindows()
        mac.shown(retried, .agent(.claudeAgent))
        #expect(retried == .connected)

        // The person closes the sign-in window: a plain sentence; Try again signs in.
        let codex = try mac.installExecutable("Library/Application Support/Cherry Flow/tools/bin/codex")
        mac.planWindow(.codex, [.cancel, .signIn])
        let cancelled = await onboarding.connect(.agent(.codex)) { await mac.changed($0, .agent(.codex)) }
        await mac.closeWindows()
        mac.shown(cancelled, .agent(.codex))
        #expect(cancelled == .problem(.loginCancelled))
        let page = try #require(mac.pages.last)
        #expect(mac.windowSteps.suffix(2) == [.show(page), .close(.problem(.loginCancelled))])
        for language in ["en", "pt-BR"] {
            let message = withCoreText(try catalogHook(language)) { OnboardingProblem.loginCancelled.message }
            #expect(technicalWords(in: message) == [], "\(language): \(message)")
        }
        let again = await onboarding.retry(.agent(.codex)) { await mac.changed($0, .agent(.codex)) }
        await mac.closeWindows()
        mac.shown(again, .agent(.codex))
        #expect(again == .connected)
        #expect(mac.windowSteps.last == .close(.connected))
        // Try again starts a new sign-in; the cancelled one was stopped.
        #expect(mac.loginCommands.suffix(2) == [[codex, "login"], [codex, "login"]])
        #expect(mac.loginExits == [0, 143, 0])

        mac.expectNothingTechnical()
    }

    @Test("S5 GitHub do zero e lista de repos")
    func githubFromNothingThenRepos() async throws {
        let mac = try FakeMac()
        defer { mac.remove() }
        mac.setAppleTools(installed: false)
        let onboarding = mac.onboarding()
        #expect(onboarding.inspect(.github) == .notFound)

        let final = await onboarding.connect(.github) { await mac.changed($0, .github) }
        await mac.closeWindows()
        mac.shown(final, .github)
        #expect(final == .connected)

        // Apple's own window for git: `xcode-select -p` fails, the install is asked once, then it passes.
        #expect(mac.commands.filter { $0 == ["/usr/bin/xcode-select", "--install"] }.count == 1)
        let checks = mac.appleToolsChecks
        #expect(checks.first == false)
        #expect(checks.last == true)
        // gh from its release, into the app's tools folder.
        let gh = appToolsDirectory(home: mac.home.path).appendingPathComponent("gh").path
        #expect(mac.downloads == [
            "https://api.github.com/repos/cli/cli/releases/latest",
            "https://github.com/cli/cli/releases/download/v2.63.0/gh_2.63.0_checksums.txt",
            "https://github.com/cli/cli/releases/download/v2.63.0/gh_2.63.0_macOS_arm64.zip",
        ])
        #expect(try Data(contentsOf: URL(fileURLWithPath: gh)) == Data(contentsOf: fixtures.appendingPathComponent("gh_2.63.0_macOS_arm64/bin/gh")))
        // The one-time code in the app's panel, Connected, then git pointed at the login.
        // Written out, not taken from the app: gh 2.40.0 knows every flag, and there is no --clipboard.
        #expect(mac.loginCommands == [[gh, "auth", "login", "--hostname", "github.com", "--web", "--git-protocol", "https"]])
        let states = mac.states
        try #require(states.count == 3)
        #expect(states[0] == .waitingForAppleTools)
        #expect(states[1] == .installing)
        guard case .waitingForLogin = states[2] else { Issue.record("expected the sign-in step, got \(states[2])"); return }
        let device = URL(string: "https://github.com/login/device")!
        #expect(mac.windowSteps == [.showCode(deviceCodeLines(code: "1A2B-3C4D"), device), .close(.connected)])
        #expect(loginWindowAllows(device, for: .github, page: device))
        let setupGit = try #require(mac.commands.first { $0.contains("setup-git") })
        #expect(setupGit.suffix(5) == [gh, "auth", "setup-git", "--hostname", "github.com"])
        #expect(onboarding.inspect(.github) == .connected)

        // Add project… lists the repos through the gh the app installed, found first.
        let tools = ToolPaths(home: mac.home.path, path: "")
        #expect(tools.gh == gh)
        let listed = loadGitHubRepos(tools: tools, runner: mac, log: { mac.log($0) })
        #expect(listed == .repos(try mac.fixtureRepos()))
        guard case .repos(let repos) = listed else { return }
        #expect(repos.map(\.fullName) == ["invented-owner/garden-notes", "invented-team/seed-catalog"])

        // Signed out, the picker says so plainly and offers Connect GitHub.
        mac.signOut(.gh)
        #expect(loadGitHubRepos(tools: tools, runner: mac, log: { mac.log($0) }) == .notLoggedIn)
        // The sign-in window's title, the code panel's title and instruction, and its Copy and Copied buttons, from
        // the app's catalog.
        let visible = [
            ("GitHubRepos", ["GitHub is not connected yet.", "Connect GitHub"]),
            ("LoginWindow", ["Sign in", "GitHub code", "Type this code on the GitHub page", "Copy", "Copied"]),
        ]
        let catalog = try catalogStrings()
        for (table, keys) in visible {
            for key in keys {
                let entry = catalog[table]?[key]
                for language in ["en", "pt-BR"] {
                    let phrase = try #require(plainValue(entry, language) ?? (language == "en" ? key : nil), "\(table) \(key) has no \(language)")
                    #expect(language == "en" || phrase != key, "\(key) is not translated")
                    #expect(technicalWords(in: phrase) == [], "\(language): \(phrase)")
                }
            }
        }

        mac.expectNothingTechnical()
    }
}

private let oldHomebrewCodex = "/opt/homebrew/bin/codex"

/// Before the person confirms: the settings hold the fixture's bytes and no copy was made.
private func expectUntouched(_ mac: FakeMac, _ provider: AgentProvider, fixture: String, file: URL) throws {
    #expect(try Data(contentsOf: file) == Data(contentsOf: fixtures.appendingPathComponent(fixture)))
    #expect(!FileManager.default.fileExists(atPath: providerConfigBackupRoot(provider, home: mac.home).path))
}

/// True when one dated copy holds the original's bytes and the file has lost `removed` but kept `kept`.
private func copiedAndFixed(_ mac: FakeMac, _ provider: AgentProvider, fixture: String, file: URL, removed: String, kept: String) -> Bool {
    let root = providerConfigBackupRoot(provider, home: mac.home)
    guard let folders = try? FileManager.default.contentsOfDirectory(atPath: root.path), folders.count == 1,
          let copy = try? Data(contentsOf: root.appendingPathComponent(folders[0]).appendingPathComponent(file.lastPathComponent)),
          let original = try? Data(contentsOf: fixtures.appendingPathComponent(fixture)), copy == original,
          let data = try? Data(contentsOf: file),
          let now = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return false }
    return now[removed] == nil && now[kept] != nil
}

/// A dated copy of the settings with the very bytes of the original, and the file fixed in place.
private func expectCopyAndFix(_ mac: FakeMac, _ provider: AgentProvider, fixture: String, file: URL, removed: String, kept: String) throws {
    let root = providerConfigBackupRoot(provider, home: mac.home)
    let folders = try FileManager.default.contentsOfDirectory(atPath: root.path)
    try #require(folders.count == 1)
    let copy = root.appendingPathComponent(folders[0]).appendingPathComponent(file.lastPathComponent)
    #expect(try Data(contentsOf: copy) == Data(contentsOf: fixtures.appendingPathComponent(fixture)))
    let now = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
    #expect(now[removed] == nil)
    #expect(now[kept] != nil)
    #expect(try !String(contentsOf: file, encoding: .utf8).contains(mac.token))
}

/// Time for Apple's window that moves only when the setup sleeps.
private final class InstantClock: Sendable {
    private let time = Mutex<TimeInterval>(0)
    var clock: GitHubSetupClock {
        GitHubSetupClock(now: { [self] in time.withLock { $0 } }, sleep: { [self] seconds in time.withLock { $0 += seconds } })
    }
}

/// True when a command, or a line of a script, asks for the Terminal, AppleScript, `open` (by path or by name), npm,
/// Homebrew or sudo.
private func isForbidden(_ command: [String]) -> Bool {
    let words = command.flatMap { $0.split { !$0.isLetter && !$0.isNumber }.map(String.init) }
    return command.contains { $0.contains("Terminal") || $0.contains("osascript") || $0.contains("/usr/bin/open") }
        || words.contains { ["npm", "brew", "sudo", "open"].contains($0) }
}

/// What the person does in the sign-in window when a page or code shows up.
private enum WindowAction: Sendable {
    case signIn
    case cancel
}

/// A Mac with nothing on it but a temporary home. Every command, download, sign-in and log line is recorded.
private final class FakeMac: CommandRunner, ToolDownloader, ConnectivityProbe, Sendable {
    let home: URL
    let token: String
    private struct State {
        var commands: [[String]] = []
        var unexpected: [[String]] = []
        var downloads: [String] = []
        var logs: [String] = []
        var online = true
        var outside: Set<String> = []
        var signedIn: Set<ManagedTool> = []
        var appleTools = true
        var appleToolsRequested = false
        var appleToolsChecks: [Bool] = []
        var checksSinceRequest = 0
        var gitUsesGH = false
        var installScriptsRun = 0
        var windowPlan: [ManagedTool: [WindowAction]] = [:]
        var windowSteps: [LoginWindowStep] = []
        var pages: [URL] = []
        var windows: [Task<Void, Never>] = []
        var states: [OnboardingState] = []
        var shown: [String] = []
        var logins: [(tool: ManagedTool?, args: [String], process: FakeLoginProcess)] = []
        var tokenFed: [ManagedTool] = []
        var browserHelpers = 0
        var loginChecks: [ManagedTool: @Sendable () -> Bool] = [:]
        var loginCheckResults: [ManagedTool: [Bool]] = [:]
    }
    private let state = Mutex(State())
    private let real = ProcessRunner(environment: ["PATH": "/usr/bin:/bin"])

    init() throws {
        token = try requiredToken()
        home = FileManager.default.temporaryDirectory.appendingPathComponent("cf-simple-onboarding-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
    }

    func remove() { try? FileManager.default.removeItem(at: home) }

    var commands: [[String]] { state.withLock { $0.commands } }
    var downloads: [String] { state.withLock { $0.downloads } }
    var states: [OnboardingState] { state.withLock { $0.states } }
    var windowSteps: [LoginWindowStep] { state.withLock { $0.windowSteps } }
    var pages: [URL] { state.withLock { $0.pages } }
    var appleToolsChecks: [Bool] { state.withLock { $0.appleToolsChecks } }
    var installScriptsRun: Int { state.withLock { $0.installScriptsRun } }
    var loginCommands: [[String]] { state.withLock { $0.logins.map(\.args) } }
    var loginExits: [Int32?] { state.withLock { $0.logins.map(\.process.exitStatus) } }
    var browserHelpers: Int { state.withLock { $0.browserHelpers } }
    func tokenFed(by tool: ManagedTool) -> Int { state.withLock { $0.tokenFed.filter { $0 == tool }.count } }
    func loginCheckResults(_ tool: ManagedTool) -> [Bool] { state.withLock { $0.loginCheckResults[tool] ?? [] } }

    /// Runs `check` the moment `tool`'s sign-in starts, before it can print anything.
    func checkWhenLoginStarts(_ tool: ManagedTool, _ check: @escaping @Sendable () -> Bool) {
        state.withLock { $0.loginChecks[tool] = check }
    }

    /// Notes that the invented token went out in `tool`'s output, so the leak checks below test something.
    func fedToken(_ tool: ManagedTool) { state.withLock { $0.tokenFed.append(tool) } }

    func setOnline(_ online: Bool) { state.withLock { $0.online = online } }
    func setAppleTools(installed: Bool) { state.withLock { $0.appleTools = installed } }
    func addOutside(_ path: String) { state.withLock { _ = $0.outside.insert(path) } }
    func planWindow(_ tool: ManagedTool, _ actions: [WindowAction]) { state.withLock { $0.windowPlan[tool] = actions } }
    func log(_ line: String) { state.withLock { $0.logs.append(line) } }
    func signOut(_ tool: ManagedTool) { state.withLock { _ = $0.signedIn.remove(tool) } }

    // MARK: The home

    /// A file from the fixtures at `relative` inside the home.
    func place(_ fixture: String, at relative: String) throws -> URL {
        let file = home.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: fixtures.appendingPathComponent(fixture), to: file)
        return file
    }

    func installExecutable(_ relative: String) throws -> String {
        let file = home.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        return file.path
    }

    /// The layout the official script leaves: `~/.local/bin/claude` linked to a file in `~/.local/share/claude/versions`.
    @discardableResult
    func installNativeClaude() throws -> String {
        let binary = try installExecutable(".local/share/claude/versions/2.1.400")
        let launcher = home.appendingPathComponent(".local/bin/claude")
        try FileManager.default.createDirectory(at: launcher.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: launcher.path, withDestinationPath: binary)
        return launcher.path
    }

    /// Only what is in the temporary home, plus the invented paths outside it: nothing installed on this Mac counts.
    func exists(_ path: String) -> Bool {
        if state.withLock({ $0.outside.contains(path) }) { return true }
        return path.hasPrefix(home.path + "/") && FileManager.default.isExecutableFile(atPath: path)
    }

    func fixtureRepos() throws -> [GitHubRepo] {
        try JSONDecoder().decode([GitHubRepo].self, from: Data(contentsOf: fixtures.appendingPathComponent("repos.json")))
    }

    // MARK: The app's onboarding on this Mac

    /// The app's `Onboarding`, with the live setup pieces (`AgentSetup`, `GitHubSetup`, `LoginCapture`, the settings fix)
    /// pointed at this Mac. Only the clock of Apple's window and the pause between sign-in checks are faster.
    func onboarding() -> Onboarding {
        let home = home
        let locate: @Sendable (AgentProvider) -> String? = { [self] provider in
            locateAgentCLI(provider, home: home.path, path: "") { exists($0) }
        }
        let setup = AgentSetup(
            runner: { [self] _ in self }, downloader: self, locate: locate, home: home, arch: "arm64",
            environment: ["HOME": home.path, "PATH": "/usr/bin:/bin"]
        )
        let clock = InstantClock()
        let github = GitHubSetup(
            home: home.path, roots: [appToolsDirectory(home: home.path).path, "/usr/bin"], runner: self, downloader: self,
            clock: clock.clock,
            arch: "arm64", log: { [self] in log($0) }
        )
        return Onboarding(
            runner: { [self] _ in self },
            locate: locate,
            connectivity: self,
            setup: { provider, progress in await setup.ensureReady(provider, progress: progress) },
            login: { [self] provider, cli in
                signIn(.agent(provider), cli: cli, source: { toolSource($0).login }) { readLoginState(provider, cli: cli, runner: self, home: home) }
            },
            github: GitHubOnboarding(setup: github, login: { [self] gh in
                let source = GitHubOnboarding.loginSource()
                return signIn(.github, cli: gh, source: { _ in source }) { GitHubOnboarding.readLoggedIn(github) ? .connected : .signedOut }
            }),
            home: home
        )
    }

    /// `Onboarding.captureLogin` with this Mac's sign-in process, a log that is kept, and a short pause between checks.
    private func signIn(
        _ target: LoginTarget, cli: String, source: @escaping @Sendable (ManagedTool) -> LoginSource?,
        status: @escaping @Sendable () -> AgentLoginState
    ) -> LoginSession {
        let capture = LoginCapture(log: { [self] in log($0) })
        let events = capture.start(
            target,
            tools: LoginTools(path: { _ in cli }, source: source, environment: ["HOME": home.path, "PATH": "/usr/bin:/bin"]),
            process: FakeLoginProcess(mac: self),
            status: { _ in await Task.detached { status() }.value },
            pause: { _ in try? await Task.sleep(for: .milliseconds(5)) }
        )
        return LoginSession(events: events, cancel: { capture.cancel() })
    }

    // MARK: The screen and the sign-in window

    /// What the screen hears. A sign-in opens the window, which reads the session's events.
    func changed(_ new: OnboardingState, _ target: OnboardingTarget) async {
        shown(new, target)
        state.withLock { $0.states.append(new) }
        guard case .waitingForLogin(let session) = new else { return }
        let window = Task { [self] in await window(session) }
        state.withLock { $0.windows.append(window) }
    }

    /// The window as `LoginWindowPlan` drives it: a page or a code shows, the person signs in or closes it.
    private func window(_ session: LoginSession) async {
        for await event in session.events {
            let step = loginWindowStep(for: event)
            state.withLock { $0.windowSteps.append(step) }
            let page: URL
            switch step {
            case .show(let url):
                page = url
                // The window's title, as `LoginWindow` sets it.
                for language in ["en", "pt-BR"] {
                    let title = screenHook(language)("Sign in", "LoginWindow")
                    state.withLock { $0.shown.append(title) }
                }
            case .showCode(let lines, let url):
                page = url
                // The code panel: its title, the instruction and the Copy and Copied buttons, as `LoginWindow` shows them.
                for language in ["en", "pt-BR"] {
                    let hook = screenHook(language)
                    let instruction = withCoreText(hook) { deviceCodeLines(code: lines.code).instruction }
                    let labels = ["Sign in", "GitHub code", "Copy", "Copied"].map { hook($0, "LoginWindow") }
                    state.withLock { $0.shown.append(contentsOf: [instruction] + labels) }
                }
            case .close: continue
            }
            let (tool, action) = state.withLock { current -> (ManagedTool?, WindowAction) in
                current.pages.append(page)
                let tool = current.logins.last?.tool
                guard let tool, var plan = current.windowPlan[tool], !plan.isEmpty else { return (tool, .signIn) }
                let next = plan.removeFirst()
                current.windowPlan[tool] = plan
                return (tool, next)
            }
            switch action {
            case .cancel: session.cancel()
            case .signIn:
                // Login and password typed on the official page: the provider now says Connected.
                guard let tool else { continue }
                let process = state.withLock { current in
                    current.signedIn.insert(tool)
                    return current.logins.last?.process
                }
                process?.finish(exit: 0)
            }
        }
    }

    /// Waits until every window opened so far has closed.
    func closeWindows() async {
        let windows = state.withLock { current in
            defer { current.windows = [] }
            return current.windows
        }
        for window in windows { await window.value }
    }

    /// Every sentence the screen shows for `state`, in English and Brazilian Portuguese.
    func shown(_ onboarding: OnboardingState, _ target: OnboardingTarget) {
        for language in ["en", "pt-BR"] {
            let phrases = withCoreText(screenHook(language)) { screenPhrases(onboarding, target) }
            state.withLock { $0.shown.append(contentsOf: phrases) }
        }
    }

    func loginStarted(_ args: [String], process: FakeLoginProcess) -> ManagedTool? {
        let tool = args.first.flatMap { ManagedTool(rawValue: URL(fileURLWithPath: $0).lastPathComponent) }
        let check = state.withLock { current -> (@Sendable () -> Bool)? in
            current.commands.append(args)
            current.logins.append((tool, args, process))
            return tool.flatMap { current.loginChecks[$0] }
        }
        if let tool, let check {
            let passed = check()
            state.withLock { $0.loginCheckResults[tool, default: []].append(passed) }
        }
        return tool
    }

    /// Nothing asked for the Terminal, a package manager or an administrator; every sentence shown is plain; no log
    /// line, sentence or state holds the invented token; and the Mac was never asked something it does not know.
    func expectNothingTechnical() {
        let (commands, unexpected, logs, shown, states) = state.withLock { ($0.commands, $0.unexpected, $0.logs, $0.shown, $0.states) }
        #expect(unexpected.isEmpty, "unexpected commands: \(unexpected)")
        #expect(state.withLock { !$0.tokenFed.isEmpty }, "the invented token never went out, so the leak checks tested nothing")
        for command in commands { #expect(!isForbidden(command), "\(command)") }
        #expect(!shown.isEmpty)
        for phrase in shown {
            #expect(technicalWords(in: phrase) == [], "\(phrase)")
            #expect(!phrase.contains(token))
        }
        #expect(!logs.isEmpty)
        for line in logs { #expect(!line.contains(token), "\(line)") }
        #expect(!String(describing: states).contains(token))
    }

    /// Claude's sign-in calls the app's `BROWSER` program with the page, and that program alone must hand the page to the
    /// app. Every line of it is recorded first, and a forbidden one stops it from running at all. It then runs traced
    /// (`sh -x`), with stand-ins for `open`, `osascript`, `sudo`, `npm` and `brew` first on its PATH, and every command it
    /// ran is recorded too, so all of it falls under the forbidden-command check. True only when it exited 0 and left
    /// exactly this page where the app reads it; the app reads that file only after the sign-in command has started.
    func runBrowserHelper(_ helper: String, page: String) -> Bool {
        let body = (try? String(contentsOfFile: helper, encoding: .utf8)) ?? ""
        let lines = body.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("#") }
        let commands = [["/bin/sh", helper, page]] + lines.map { [$0] }
        state.withLock {
            $0.commands.append(contentsOf: commands)
            $0.browserHelpers += 1
        }
        guard !lines.isEmpty, !commands.contains(where: isForbidden), let shims = try? browserShims() else { return false }
        let traced = ProcessRunner(environment: ["PATH": "\(shims.path):/usr/bin:/bin", "HOME": home.path])
            .run(["/bin/sh", "-x", helper, page], in: home)
        // Each traced line starts with `+`: one command the program ran, with its words expanded.
        let ran = traced.err.split(whereSeparator: \.isNewline).filter { $0.hasPrefix("+") }.map { [String($0.drop { $0 == "+" || $0 == " " })] }
        let called = ((try? String(contentsOf: shims.appendingPathComponent("called"), encoding: .utf8)) ?? "")
            .split(whereSeparator: \.isNewline).map { [String($0)] }
        state.withLock { $0.commands.append(contentsOf: ran + called) }
        let written = try? String(contentsOfFile: (helper as NSString).deletingLastPathComponent + "/url", encoding: .utf8)
        return traced.status == 0 && !ran.isEmpty && called.isEmpty && !(ran + called).contains(where: isForbidden)
            && written?.trimmingCharacters(in: .newlines) == page
    }

    /// A folder of programs named like the ones the sign-in must never use. Each one notes its call and fails.
    private func browserShims() throws -> URL {
        let shims = home.appendingPathComponent("browser-shims", isDirectory: true)
        try FileManager.default.createDirectory(at: shims, withIntermediateDirectories: true)
        let log = shims.appendingPathComponent("called")
        for name in ["open", "osascript", "sudo", "npm", "brew"] {
            let shim = shims.appendingPathComponent(name)
            let script = "#!/bin/sh\nprintf '%s\\n' \"\(name) $*\" >> '\(log.path)'\nexit 1\n"
            try Data(script.utf8).write(to: shim)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: shim.path)
        }
        return shims
    }

    // MARK: Connectivity and downloads

    func isOnline() async -> Bool { state.withLock { $0.online } }

    private func requireOnline(_ url: URL) throws {
        let online = state.withLock { current in
            if current.online { current.downloads.append(url.absoluteString) }
            return current.online
        }
        guard online else { throw URLError(.notConnectedToInternet) }
    }

    func data(_ url: URL) async throws -> Data {
        try requireOnline(url)
        switch url.absoluteString {
        case "https://api.github.com/repos/openai/codex/releases/latest": return try Data(contentsOf: fixtures.appendingPathComponent("codex-release.json"))
        case "https://api.github.com/repos/cli/cli/releases/latest": return try Data(contentsOf: fixtures.appendingPathComponent("gh-release.json"))
        default: throw ToolDownloadHTTPError(status: 404)
        }
    }

    func file(_ url: URL, to: URL) async throws {
        try requireOnline(url)
        let source = fixtures.appendingPathComponent(url.lastPathComponent)
        guard url.host == "github.com", FileManager.default.fileExists(atPath: source.path) else { throw ToolDownloadHTTPError(status: 404) }
        try FileManager.default.copyItem(at: source, to: to)
    }

    // MARK: Commands

    private static let ok = CommandResult(status: 0, out: "", err: "")

    func run(_ args: [String], in dir: URL) -> CommandResult {
        state.withLock { $0.commands.append(args) }
        guard let program = args.first else { return unexpected(args) }
        let rest = Array(args.dropFirst())
        switch program {
        case "/usr/bin/curl": return downloadScript(args)
        case "/bin/bash": return runScript(rest)
        case "/usr/bin/shasum":
            // The real checksum of the downloaded bytes; Linux has the same tool under another name.
            return FileManager.default.isExecutableFile(atPath: program) ? real.run(args, in: dir) : real.run(["/usr/bin/sha256sum", args[args.count - 1]], in: dir)
        case "/usr/bin/tar", "/bin/chmod", "/bin/cp", "/bin/mv", "/bin/rm":
            return real.run(args, in: dir)
        case "/usr/bin/zipinfo", "/usr/bin/ditto": return unzip(args, in: dir)
        // The invented release carries no vendor signature; ToolDownloadTests checks that step.
        case "/usr/bin/codesign": return Self.ok
        case "/usr/bin/xattr": return rest.first == "-p" ? CommandResult(status: 1, out: "", err: "") : Self.ok
        case "/usr/bin/xcode-select": return xcodeSelect(rest)
        case "/usr/bin/git":
            guard rest == ["--version"], state.withLock({ $0.appleTools }) else { return unexpected(args) }
            return CommandResult(status: 0, out: "git version 2.50.1 (Apple Git-155)\n", err: "")
        case "/usr/bin/env": return env(rest)
        default: return cli(program, rest)
        }
    }

    func refused(_ args: [String]) { state.withLock { $0.unexpected.append(args) } }

    private func unexpected(_ args: [String]) -> CommandResult {
        state.withLock { $0.unexpected.append(args) }
        return CommandResult(status: 127, out: "", err: "")
    }

    /// `curl -o <file> <script>`: the official script, or no connection.
    private func downloadScript(_ args: [String]) -> CommandResult {
        guard args.last == "https://claude.ai/install.sh", let at = args.firstIndex(of: "-o"), at + 1 < args.count else { return unexpected(args) }
        guard state.withLock({ $0.online }) else { return CommandResult(status: 6, out: "", err: "") }
        do {
            try FileManager.default.copyItem(at: fixtures.appendingPathComponent("claude-install.sh"), to: URL(fileURLWithPath: args[at + 1]))
            return Self.ok
        } catch {
            return CommandResult(status: 23, out: "", err: "")
        }
    }

    /// The downloaded official script is never run here: the fake Mac lays out what it installs.
    private func runScript(_ rest: [String]) -> CommandResult {
        guard rest.count == 1, let script = try? Data(contentsOf: URL(fileURLWithPath: rest[0])),
              script == (try? Data(contentsOf: fixtures.appendingPathComponent("claude-install.sh"))) else { return unexpected(["/bin/bash"] + rest) }
        do {
            try installNativeClaude()
            state.withLock { $0.installScriptsRun += 1 }
            return Self.ok
        } catch {
            return CommandResult(status: 1, out: "", err: "")
        }
    }

    /// The real `zipinfo` and `ditto` on a Mac; on Linux, which has neither, the archive's one folder is copied.
    private func unzip(_ args: [String], in dir: URL) -> CommandResult {
        if FileManager.default.isExecutableFile(atPath: args[0]) { return real.run(args, in: dir) }
        let folder = "gh_2.63.0_macOS_arm64"
        if args[0] == "/usr/bin/zipinfo" { return CommandResult(status: 0, out: "\(folder)/\n\(folder)/bin/\n\(folder)/bin/gh\n", err: "") }
        let into = URL(fileURLWithPath: args[args.count - 1]).appendingPathComponent(folder)
        do {
            try FileManager.default.copyItem(at: fixtures.appendingPathComponent(folder), to: into)
            return Self.ok
        } catch {
            return CommandResult(status: 1, out: "", err: "")
        }
    }

    /// `-p` fails until the person finishes Apple's window, which takes one check after `--install`.
    private func xcodeSelect(_ rest: [String]) -> CommandResult {
        switch rest {
        case ["-p"]:
            let ready = state.withLock { current -> Bool in
                if current.appleToolsRequested {
                    current.checksSinceRequest += 1
                    if current.checksSinceRequest > 1 { current.appleTools = true }
                }
                current.appleToolsChecks.append(current.appleTools)
                return current.appleTools
            }
            return ready ? CommandResult(status: 0, out: "/Library/Developer/CommandLineTools\n", err: "") : CommandResult(status: 2, out: "", err: "")
        case ["--install"]:
            state.withLock { $0.appleToolsRequested = true }
            return CommandResult(status: 0, out: "", err: "xcode-select: note: install requested for command line developer tools\n")
        default:
            return unexpected(["/usr/bin/xcode-select"] + rest)
        }
    }

    /// `env … gh auth setup-git` and `env … git config` with the home pinned inside the temporary one.
    private func env(_ rest: [String]) -> CommandResult {
        let gh = appToolsDirectory(home: home.path).appendingPathComponent("gh").path
        if rest.suffix(5) == [gh, "auth", "setup-git", "--hostname", "github.com"], rest.contains("HOME=\(home.path)") {
            state.withLock { $0.gitUsesGH = true }
            return Self.ok
        }
        if rest.suffix(5) == ["/usr/bin/git", "config", "-z", "--get-regexp", #"^credential\..*helper$"#] {
            guard state.withLock({ $0.gitUsesGH }) else { return CommandResult(status: 1, out: "", err: "") }
            return CommandResult(status: 0, out: "credential.https://github.com.helper\n!'\(gh)' auth git-credential\0", err: "")
        }
        return unexpected(["/usr/bin/env"] + rest)
    }

    /// The CLIs, answered from what this Mac has and who signed in. Status output carries the invented token, which
    /// must never reach a log or the screen.
    private func cli(_ program: String, _ rest: [String]) -> CommandResult {
        guard exists(program), let tool = ManagedTool(rawValue: URL(fileURLWithPath: program).lastPathComponent) else {
            return unexpected([program] + rest)
        }
        let result = answer(tool, program, rest)
        if (result.out + result.err).contains(token) { fedToken(tool) }
        return result
    }

    private func answer(_ tool: ManagedTool, _ program: String, _ rest: [String]) -> CommandResult {
        let signedIn = state.withLock { $0.signedIn.contains(tool) }
        switch (tool, rest) {
        case (.claude, ["--version"]): return CommandResult(status: 0, out: "2.1.400 (Claude Code)\n", err: "")
        case (.codex, ["--version"]):
            return CommandResult(status: 0, out: program == oldHomebrewCodex ? "codex-cli 0.100.0\n" : "codex-cli 0.180.0\n", err: "")
        case (.agy, ["--version"]): return CommandResult(status: 0, out: "1.0.0\n", err: "")
        case (.gh, ["--version"]): return CommandResult(status: 0, out: "gh version 2.63.0 (2026-01-01)\n", err: "")
        case (.claude, ["auth", "status", "--json"]):
            return signedIn
                ? CommandResult(status: 0, out: #"{"loggedIn":true,"authMethod":"claude.ai","orgId":"\#(token)"}"#, err: "")
                : CommandResult(status: 1, out: #"{"loggedIn":false}"#, err: "")
        case (.codex, ["login", "status"]):
            return signedIn
                ? CommandResult(status: 0, out: "", err: "Logged in using ChatGPT\nAccount: \(token)\n")
                : CommandResult(status: 1, out: "", err: "Not logged in (session \(token))\n")
        case (.agy, ["login", "--status"]):
            return CommandResult(status: signedIn ? 0 : 1, out: signedIn ? "Signed in (\(token))\n" : "", err: "")
        case (.gh, ["auth", "status", "--hostname", "github.com"]):
            return signedIn
                ? CommandResult(status: 0, out: "github.com\n  ✓ Logged in to github.com account invented-owner\n  - Token: \(token)\n", err: "")
                : CommandResult(status: 1, out: "", err: "You are not logged into any GitHub hosts.\n")
        case (.gh, ["api", "--paginate", "--include", "user/repos?per_page=100&affiliation=owner,collaborator,organization_member"]):
            guard signedIn else { return CommandResult(status: 4, out: "", err: "To get started with GitHub CLI, please run:  gh auth login\n") }
            let page = (try? String(contentsOf: fixtures.appendingPathComponent("repos.json"), encoding: .utf8)) ?? ""
            return CommandResult(status: 0, out: "HTTP/2.0 200 OK\r\nContent-Type: application/json\r\n\r\n" + page, err: "")
        default:
            return unexpected([program] + rest)
        }
    }
}

/// The official sign-in, as each CLI behaves without a terminal: Claude calls `BROWSER` with the page, Codex and
/// Antigravity print it, gh prints a one-time code and its page. It ends when the person signs in or it is stopped.
private final class FakeLoginProcess: LoginProcess {
    private let mac: FakeMac
    private let state = Mutex<(output: AsyncStream<String>.Continuation?, exit: Int32?)>((nil, nil))

    init(mac: FakeMac) { self.mac = mac }

    var exitStatus: Int32? { state.withLock { $0.exit } }

    func start(_ args: [String], environment: [String: String]) -> AsyncStream<String> {
        let (lines, output) = AsyncStream<String>.makeStream()
        state.withLock { $0.output = output }
        let tool = mac.loginStarted(args, process: self)
        // A sign-in command other than the official one gets nothing: no page, no code.
        guard let tool, let official = officialSignIn[tool], Array(args.dropFirst()) == official else {
            mac.refused(args)
            finish(exit: 2)
            return lines
        }
        // Each CLI's output carries the invented token too; the app reads it and must drop it.
        output.yield("Session \(mac.token)")
        mac.fedToken(tool)
        switch tool {
        case .claude:
            let page = "https://claude.ai/oauth/authorize?client_id=invented&redirect_uri=http%3A%2F%2Flocalhost%3A54545%2Fcallback"
            // The page reaches the app's own BROWSER program, never a browser.
            // No other way in: without a BROWSER program, or when it fails or leaves no page, the sign-in fails at once.
            guard let browser = environment["BROWSER"], mac.runBrowserHelper(browser, page: page) else {
                mac.refused(args + ["(BROWSER program did not deliver the page)"])
                finish(exit: 3)
                return lines
            }
        case .codex:
            output.yield("Starting local login server on http://localhost:1455.")
            output.yield("If your browser did not open, navigate to this URL to authenticate:")
            output.yield("https://auth.openai.com/oauth/authorize?client_id=invented&redirect_uri=http%3A%2F%2Flocalhost%3A1455%2Fauth%2Fcallback")
        case .agy:
            output.yield("Opening https://accounts.google.com/o/oauth2/auth?client_id=invented&redirect_uri=http%3A%2F%2Flocalhost%3A61000%2F")
        case .gh:
            output.yield("! First copy your one-time code: 1A2B-3C4D")
            output.yield("Open this URL to continue in your web browser: https://github.com/login/device")
        case .git:
            finish(exit: 127)
        }
        return lines
    }

    func finish(exit: Int32) {
        let output = state.withLock { current -> AsyncStream<String>.Continuation? in
            guard current.exit == nil else { return nil }
            current.exit = exit
            defer { current.output = nil }
            return current.output
        }
        output?.finish()
    }

    func write(_ text: String) {}

    func terminate() { finish(exit: 143) }
}

/// The app's catalog for `language`, or the English keys when it cannot be read.
private func screenHook(_ language: String) -> CoreTextHook {
    (try? catalogHook(language)) ?? { @Sendable key, _ in key }
}

/// The sentences the onboarding screen shows for a state, as `OnboardingView` picks them (its status line, the Fix
/// question and the problem under the button). The Antigravity terms alert is left out: it may name the CLI.
private func screenPhrases(_ state: OnboardingState, _ target: OnboardingTarget) -> [String] {
    let name = target.provider?.displayName ?? "GitHub"
    func text(_ key: String) -> String { coreText(key, table: "Onboarding") }
    switch state {
    case .needsConsent: return [name, text("Optional · Review terms")]
    case .notFound: return [name, text("Install and sign in")]
    case .waitingForAppleTools: return [name, text("Waiting for the Apple tools…")]
    case .installing: return [name, text("Installing…")]
    case .updating: return [name, text("Updating…")]
    case .needsLogin: return [name, text("Opening sign-in…"), text("Sign in")]
    case .waitingForLogin: return [name, text("Waiting for you to sign in…")]
    case .connected: return [name, text("Connected")]
    case .fixing: return [name, text("Fixing…")]
    case .needsFix(let issues):
        return [name, text("Needs a quick fix"), coreText("%@ needs a quick fix", table: "Onboarding", name), text("Fix"), text("Not now")]
            + issues.map(\.summary)
    case .problem(let problem): return [name, text("Try again"), problem.message]
    }
}
