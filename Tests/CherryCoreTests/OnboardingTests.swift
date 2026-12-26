import Foundation
import Synchronization
import Testing
@testable import CherryCore

private final class FakeRunner: CommandRunner {
    private struct State {
        var installed = false
        var statusReads = 0
        var commands: [[String]] = []
    }

    private let state = Mutex(State())
    private let reply: @Sendable ([String]) -> CommandResult?

    init(reply: @escaping @Sendable ([String]) -> CommandResult? = { _ in nil }) {
        self.reply = reply
    }

    var installed: Bool { state.withLock { $0.installed } }
    var commands: [[String]] { state.withLock { $0.commands } }

    func run(_ args: [String], in dir: URL) -> CommandResult {
        state.withLock {
            $0.commands.append(args)
            // Codex has a minimum version, so every Codex check starts with --version.
            if args == ["/test/codex", "--version"] { return CommandResult(status: 0, out: "codex-cli 0.180.0", err: "") }
            if let result = reply(args) { return result }
            switch args.dropFirst() {
            case ["install"]:
                $0.installed = true
            case ["login", "status"]:
                $0.statusReads += 1
                if $0.statusReads < 3 { return CommandResult(status: 1, out: "", err: "Not logged in") }
                return CommandResult(status: 0, out: "", err: "Logged in using ChatGPT")
            default:
                break
            }
            return CommandResult(status: 0, out: "", err: "")
        }
    }
}

@Suite struct OnboardingTests {
    @Test("S1 Missing Codex installs, then polls until subscription login", .timeLimit(.minutes(1)))
    func installThenLogin() async {
        let runner = FakeRunner()
        let transitions = Mutex<[OnboardingState]>([])
        let onboarding = Onboarding(
            runner: runner, locate: { _ in runner.installed ? "/test/codex" : nil },
            installCommand: { _ in ["/test/installer", "install"] }, risks: { _ in [] },
            pause: { _ in
                while !Task.isCancelled && !runner.commands.contains(["/test/codex", "login"]) { await Task.yield() }
            }
        )
        #expect(onboarding.inspect(.codex) == .notFound)
        let final = await onboarding.connect(.codex) { state in transitions.withLock { $0.append(state) } }
        #expect(transitions.withLock { $0 } == [.installing, .needsLogin, .loggingIn])
        #expect(final == .connected)
        #expect(runner.commands.filter { $0 == ["/test/codex", "login", "status"] }.count == 3)
        #expect(runner.commands.contains(["/test/codex", "login"]))
    }

    @Test("S1 Claude and Codex get a pick and fallback for each activity")
    func finishWithTwoProviders() {
        var settings = AppSettings()
        #expect(onboardingNeeded(connected: []))
        finishOnboarding(settings: &settings, connected: [.claudeAgent, .codex])
        #expect(settings.connectedProviders == ["claudeAgent", "codex"])
        #expect(!onboardingNeeded(connected: [.claudeAgent, .codex]))
        for role in ModelRole.allCases {
            let pick = settings.models[role]?.provider
            let fallback = settings.models.fallback[role.rawValue]?.first?.provider
            #expect(Set([pick, fallback].compactMap { $0 }) == ["claudeAgent", "codex"])
        }
    }

    @Test("S2 Antigravity alone covers every activity and fallback")
    func finishWithAntigravity() {
        var settings = AppSettings()
        finishOnboarding(settings: &settings, connected: [.antigravity])
        #expect(settings.connectedProviders == ["antigravity"])
        for role in ModelRole.allCases {
            #expect(settings.models[role]?.provider == "antigravity")
            #expect(settings.models.fallback[role.rawValue]?.map(\.provider) == ["antigravity"])
        }
    }

    @Test("Claude below the minimum does not run a login command")
    func oldClaude() async {
        let runner = FakeRunner { _ in CommandResult(status: 0, out: "2.1.300 (Claude Code)", err: "") }
        let onboarding = Onboarding(runner: runner, locate: { _ in "/test/claude" }, risks: { _ in [] })
        #expect(await onboarding.connect(.claudeAgent) { _ in } == .tooOld)
        #expect(runner.commands == [["/test/claude", "--version"]])
    }

    @Test("Codex API key login does not count as a connection")
    func apiKeyOnly() async {
        let runner = FakeRunner { _ in CommandResult(status: 0, out: "", err: "Logged in using an API key") }
        let onboarding = Onboarding(runner: runner, locate: { _ in "/test/codex" }, risks: { _ in [] })
        #expect(await onboarding.connect(.codex) { _ in } == .apiKeyOnly)
        #expect(runner.commands == [["/test/codex", "--version"], ["/test/codex", "login", "status"]])
    }

    @Test("Antigravity requires consent before running any command")
    func antigravityConsent() async {
        let runner = FakeRunner()
        let onboarding = Onboarding(runner: runner, locate: { _ in "/test/agy" }, risks: { _ in [] })
        #expect(onboarding.inspect(.antigravity) == .needsConsent)
        #expect(await onboarding.connect(.antigravity) { _ in } == .needsConsent)
        #expect(runner.commands.isEmpty)
        #expect(onboarding.inspect(.antigravity, allowsAntigravity: true) == .connected)
        #expect(runner.commands == [["/test/agy", "login", "--status"]])
    }

    @Test("Login stops after 150 two-second polls")
    func loginTimeout() async {
        let runner = FakeRunner { args in
            CommandResult(status: args.last == "status" ? 1 : 0, out: "", err: "")
        }
        let onboarding = Onboarding(
            runner: runner, locate: { _ in "/test/codex" }, risks: { _ in [] },
            pause: { duration in #expect(duration == .seconds(2)) }
        )
        let final = await onboarding.connect(.codex) { _ in }
        guard case .failed = final else { Issue.record("Expected login timeout"); return }
        #expect(runner.commands.filter { $0.last == "status" }.count == 151)
    }

    @Test("Onboarding view strings use the app bundle")
    func localizedView() throws {
        let lines = try sourceLines("Sources/CherryFlow/OnboardingView.swift")
        #expect(unlocalizedLiterals(in: lines).isEmpty)
        #expect(untranslatedSentences(in: lines, allow: "Onboarding").isEmpty)
    }
}
