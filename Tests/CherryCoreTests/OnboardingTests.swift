import Foundation
import Synchronization
import Testing
@testable import CherryCore

private struct FakeProbe: ConnectivityProbe {
    let online: Bool
    func isOnline() async -> Bool { online }
}

/// Answers `--version` with the given version and counts every command.
private final class FakeRunner: CommandRunner {
    let commands = Mutex<[[String]]>([])
    private let version: String

    init(version: String = "9.9.9") { self.version = version }

    func run(_ args: [String], in dir: URL) -> CommandResult {
        commands.withLock { $0.append(args) }
        if args.last == "--version" { return CommandResult(status: 0, out: version, err: "") }
        return CommandResult(status: 0, out: "", err: "")
    }
}

/// How the fake sign-in ends.
private enum LoginEnding: Sendable {
    case connects
    case waitsForCancel
}

/// Fakes for every step: install, status, sign-in. Records what ran.
private final class World: Sendable {
    struct State {
        var installed: Bool
        var tooOld: Bool
        var setups: [AgentSetupStep] = []
        var setupCalls = 0
        var logins = 0
        var ending: LoginEnding = .connects
        var signedIn = false
        var keyLogin = false
        var fixes: [[ConfigIssue]] = []
    }

    let state: Mutex<State>
    let changes = Mutex<[OnboardingState]>([])
    let home: URL

    init(installed: Bool = true, tooOld: Bool = false) throws {
        state = Mutex(State(installed: installed, tooOld: tooOld))
        home = FileManager.default.temporaryDirectory.appendingPathComponent("cf-onboarding-\(UUID())")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
    }

    func remove() { try? FileManager.default.removeItem(at: home) }

    @Sendable func record(_ change: OnboardingState) async { changes.withLock { $0.append(change) } }

    /// The steps the person saw, with the sign-in session reduced to its name.
    var labels: [String] { changes.withLock { $0 }.map(label) }

    /// `fakeFix` replaces the real copy-and-fix with one that signs a key login out and records what it was given.
    /// `realStatus` reads the sign-in through the runner, as the app does, instead of the fake answer.
    /// `fixGate`: the fake fix signals `entered`, then waits for `release` before it records anything.
    func onboarding(
        online: Bool = true, runner: FakeRunner = FakeRunner(), fakeFix: Bool = false, realStatus: Bool = false,
        fixGate: (entered: DispatchSemaphore, release: DispatchSemaphore)? = nil
    ) -> Onboarding {
        Onboarding(
            runner: { _ in runner },
            locate: { [self] provider in state.withLock { $0.installed } ? "/test/\(provider.binary)" : nil },
            connectivity: FakeProbe(online: online),
            setup: { [self] provider, progress in
                let step: AgentSetupStep? = state.withLock {
                    $0.setupCalls += 1
                    return !$0.installed ? .installing : $0.tooOld ? .updating : nil
                }
                if let step {
                    state.withLock { $0.setups.append(step) }
                    await progress(step)
                    state.withLock { $0.installed = true; $0.tooOld = false }
                }
                return .success("/test/\(provider.binary)")
            },
            status: realStatus ? nil : { @Sendable [self] _, _ in
                state.withLock { $0.keyLogin ? .apiKeyLogin : $0.signedIn ? .connected : .signedOut }
            },
            fix: fakeFix ? { @Sendable [self] issues in
                if let fixGate {
                    fixGate.entered.signal()
                    fixGate.release.wait()
                }
                state.withLock {
                    $0.fixes.append(issues)
                    if issues.contains(.loginUsesKey(.codex)) { $0.keyLogin = false }
                }
            } : nil,
            login: { [self] _, _ in
                let ending = state.withLock { current -> LoginEnding in
                    current.logins += 1
                    return current.ending
                }
                let (events, continuation) = AsyncStream<LoginEvent>.makeStream()
                continuation.yield(.open(URL(string: "https://claude.ai/login")!))
                if ending == .connects {
                    state.withLock { $0.signedIn = true }
                    continuation.yield(.connected)
                    continuation.finish()
                }
                return LoginSession(events: events) {
                    continuation.yield(.problem(.loginCancelled))
                    continuation.finish()
                }
            },
            home: home
        )
    }

    var claudeSettings: URL { home.appendingPathComponent(".claude/settings.json") }

    func writeClaudeKey(_ json: String = #"{"env":{"ANTHROPIC_API_KEY":"invented"}}"#) throws {
        try FileManager.default.createDirectory(at: claudeSettings.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(json.utf8).write(to: claudeSettings)
    }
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

@Suite struct OnboardingTests {
    @Test("sem internet: offline problem and nothing installed")
    func offline() async throws {
        let world = try World(installed: false)
        defer { world.remove() }
        let final = await world.onboarding(online: false).connect(.agent(.claudeAgent), onChange: world.record)
        #expect(final == .problem(.offline))
        #expect(world.state.withLock { $0.setupCalls } == 0)
        #expect(world.labels.isEmpty)
    }

    @Test("instala e entra: missing Claude installs, waits for sign-in, then connects", .timeLimit(.minutes(1)))
    func installThenLogin() async throws {
        let world = try World(installed: false)
        defer { world.remove() }
        let onboarding = world.onboarding()
        #expect(onboarding.inspect(.agent(.claudeAgent)) == .notFound)
        let final = await onboarding.connect(.agent(.claudeAgent), onChange: world.record)
        #expect(world.labels + [label(final)] == ["installing", "waitingForLogin", "connected"])
        #expect(onboarding.inspect(.agent(.claudeAgent)) == .connected)
    }

    @Test("atualiza antes de entrar: old Codex updates before sign-in", .timeLimit(.minutes(1)))
    func updateThenLogin() async throws {
        let world = try World(tooOld: true)
        defer { world.remove() }
        let onboarding = world.onboarding(runner: FakeRunner(version: "codex-cli 0.100.0"))
        #expect(onboarding.inspect(.agent(.codex)) == .notFound)
        let final = await onboarding.connect(.agent(.codex), onChange: world.record)
        #expect(world.labels + [label(final)] == ["updating", "waitingForLogin", "connected"])
        #expect(world.state.withLock { $0.setups } == [.updating])
    }

    @Test("pergunta uma vez antes de corrigir: key settings ask once per session, then copy, fix and sign in", .timeLimit(.minutes(1)))
    func asksOnceBeforeFixing() async throws {
        let world = try World()
        defer { world.remove() }
        try world.writeClaudeKey()
        let onboarding = world.onboarding()
        let target = OnboardingTarget.agent(.claudeAgent)

        guard case let .needsFix(issues) = onboarding.inspect(target) else { Issue.record("inspect should ask to fix"); return }
        #expect(issues == [.jsonKey(.claudeAgent, file: world.home.appendingPathComponent(".claude/settings.json"), path: ["env", "ANTHROPIC_API_KEY"])])
        let first = await onboarding.connect(target, onChange: world.record)
        #expect(first == .needsFix(issues))
        #expect(world.state.withLock { $0.logins } == 0)

        let fixed = await onboarding.applyFix(target, onChange: world.record)
        #expect(fixed == .connected)
        #expect(world.labels == ["fixing", "waitingForLogin"])
        #expect(world.state.withLock { $0.logins } == 1)
        let backups = try FileManager.default.contentsOfDirectory(atPath: providerConfigBackupRoot(.claudeAgent, home: world.home).path)
        #expect(backups.count == 1)
        #expect(configIssues(.claudeAgent, home: world.home).isEmpty)

        // The same setting comes back: this session does not ask again, and fixes it again before the sign-in.
        try world.writeClaudeKey()
        world.state.withLock { $0.signedIn = false }
        world.changes.withLock { $0 = [] }
        let again = await onboarding.connect(target, onChange: world.record)
        #expect(again == .connected)
        #expect(world.labels == ["fixing", "waitingForLogin"])
        #expect(world.state.withLock { $0.logins } == 2)
        #expect(configIssues(.claudeAgent, home: world.home).isEmpty)
        let backupsNow = try FileManager.default.contentsOfDirectory(atPath: providerConfigBackupRoot(.claudeAgent, home: world.home).path)
        #expect(backupsNow.count == 2)

        // A new session asks again.
        try world.writeClaudeKey()
        #expect(await world.onboarding().connect(target, onChange: world.record) == .needsFix(issues))
    }

    @Test("pergunta uma vez antes de corrigir: a settings file that cannot be fixed is configNotSaved")
    func fixFails() async throws {
        let world = try World()
        defer { world.remove() }
        try world.writeClaudeKey()
        let base = world.onboarding()
        let target = OnboardingTarget.agent(.claudeAgent)
        #expect(await base.connect(target, onChange: world.record) != .connected)
        // The backup root is a file, so no copy can be made and nothing is changed.
        let root = providerConfigBackupRoot(.claudeAgent, home: world.home)
        try FileManager.default.createDirectory(at: root.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: root)
        #expect(await base.applyFix(target, onChange: world.record) == .problem(.configNotSaved))
        #expect(world.state.withLock { $0.logins } == 0)
        #expect(!configIssues(.claudeAgent, home: world.home).isEmpty)
    }

    @Test("cancelado e Tentar de novo: a cancelled sign-in is loginCancelled; Try again connects", .timeLimit(.minutes(1)))
    func cancelledThenRetry() async throws {
        let world = try World()
        defer { world.remove() }
        world.state.withLock { $0.ending = .waitsForCancel }
        let onboarding = world.onboarding()
        let target = OnboardingTarget.agent(.codex)
        let cancelled = await onboarding.connect(target) { state in
            if case let .waitingForLogin(session) = state { session.cancel() }
        }
        #expect(cancelled == .problem(.loginCancelled))

        world.state.withLock { $0.ending = .connects }
        #expect(await onboarding.retry(target, onChange: world.record) == .connected)
        #expect(world.state.withLock { ($0.setupCalls, $0.logins) } == (2, 2))
    }

    @Test("The screen sees the sign-in page through the session")
    func sessionForwardsEvents() async throws {
        let world = try World()
        defer { world.remove() }
        let pages = Mutex<[LoginEvent]>([])
        let final = await world.onboarding().connect(.agent(.claudeAgent)) { state in
            guard case let .waitingForLogin(session) = state else { return }
            Task { for await event in session.events { pages.withLock { $0.append(event) } } }
        }
        #expect(final == .connected)
        for _ in 0..<1000 where pages.withLock({ $0.count }) < 2 { await Task.yield() }
        #expect(pages.withLock { $0 } == [.open(URL(string: "https://claude.ai/login")!), .connected])
    }

    @Test("An install problem comes back as is")
    func installProblem() async throws {
        let world = try World(installed: false)
        defer { world.remove() }
        let onboarding = Onboarding(
            runner: { _ in FakeRunner() }, locate: { _ in nil }, connectivity: FakeProbe(online: true),
            setup: { _, progress in
                await progress(.installing)
                return .failure(.noSpace)
            },
            login: { _, _ in Issue.record("no sign-in after a failed install"); return LoginSession(events: AsyncStream { $0.finish() }) {} },
            home: world.home
        )
        #expect(await onboarding.connect(.agent(.codex), onChange: world.record) == .problem(.noSpace))
        #expect(world.labels == ["installing"])
    }

    @Test("Antigravity requires consent before running anything")
    func antigravityConsent() async throws {
        let world = try World()
        defer { world.remove() }
        let runner = FakeRunner()
        let onboarding = world.onboarding(runner: runner, realStatus: true)
        #expect(onboarding.inspect(.agent(.antigravity)) == .needsConsent)
        #expect(await onboarding.connect(.agent(.antigravity), onChange: world.record) == .needsConsent)
        #expect(await onboarding.applyFix(.agent(.antigravity), onChange: world.record) == .needsConsent)
        #expect(await onboarding.retry(.agent(.antigravity), onChange: world.record) == .needsConsent)
        #expect(world.state.withLock { $0.setupCalls } == 0)
        #expect(runner.commands.withLock { $0 } == [])
        // With consent, the real status check runs the CLI: agy has no minimum version, so it is the only command.
        #expect(onboarding.inspect(.agent(.antigravity), allowsAntigravity: true) == .connected)
        #expect(runner.commands.withLock { $0 } == [["/test/agy", "login", "--status"]])
    }

    @Test("A shown issue that went away before Fix is not counted as confirmed", .timeLimit(.minutes(1)))
    func goneIssueNotConfirmed() async throws {
        let world = try World()
        defer { world.remove() }
        try world.writeClaudeKey(#"{"apiKeyHelper":"invented","env":{"ANTHROPIC_API_KEY":"invented"}}"#)
        let onboarding = world.onboarding()
        let target = OnboardingTarget.agent(.claudeAgent)
        guard case .needsFix = await onboarding.connect(target, onChange: world.record) else { Issue.record("expected a question"); return }
        // The helper goes away on its own before the click; only the key is fixed.
        try world.writeClaudeKey()
        #expect(await onboarding.applyFix(target, onChange: world.record) == .connected)
        // The helper comes back in the same session: it was never fixed, so it is asked about.
        try world.writeClaudeKey(#"{"apiKeyHelper":"invented"}"#)
        world.state.withLock { $0.signedIn = false }
        let helper = ConfigIssue.jsonKey(.claudeAgent, file: world.claudeSettings, path: ["apiKeyHelper"])
        #expect(await onboarding.connect(target, onChange: world.record) == .needsFix([helper]))
    }

    @Test("A fix waiting behind another one never runs once its onboarding is closed", .timeLimit(.minutes(1)))
    func cancelledWhileWaitingForAnotherFix() async throws {
        let first = try World(), second = try World()
        defer { first.remove(); second.remove() }
        let target = OnboardingTarget.agent(.codex)
        let gate = (entered: DispatchSemaphore(value: 0), release: DispatchSemaphore(value: 0))
        first.state.withLock { $0.keyLogin = true }
        second.state.withLock { $0.keyLogin = true }
        let holding = first.onboarding(fakeFix: true, fixGate: gate)
        let waiting = second.onboarding(fakeFix: true)
        #expect(await holding.connect(target, onChange: first.record) == .needsFix([.loginUsesKey(.codex)]))
        #expect(await waiting.connect(target, onChange: second.record) == .needsFix([.loginUsesKey(.codex)]))

        // The first fix takes the lock and stays inside it.
        let firstTask = Task { await holding.applyFix(target, onChange: first.record) }
        await withCheckedContinuation { done in DispatchQueue.global().async { gate.entered.wait(); done.resume() } }

        // The second gets past every check before the lock and waits for it.
        let secondTask = Task { await waiting.applyFix(target, onChange: second.record) }
        while !second.labels.contains("fixing") { await Task.yield() }
        try await Task.sleep(for: .milliseconds(300))
        secondTask.cancel()
        gate.release.signal()

        #expect(await firstTask.value == .connected)
        #expect(await secondTask.value == .problem(.loginCancelled))
        #expect(second.state.withLock { $0.fixes }.isEmpty)
        #expect(second.state.withLock { $0.logins } == 0)
    }

    @Test("A closed onboarding starts no fix and no sign-in", .timeLimit(.minutes(1)))
    func cancelledStartsNothing() async throws {
        let world = try World()
        defer { world.remove() }
        try world.writeClaudeKey()
        let onboarding = world.onboarding()
        let target = OnboardingTarget.agent(.claudeAgent)
        guard case .needsFix = await onboarding.connect(target, onChange: world.record) else { Issue.record("expected a question"); return }
        let task = Task { () -> OnboardingState in
            withUnsafeCurrentTask { $0?.cancel() }
            return await onboarding.applyFix(target, onChange: world.record)
        }
        #expect(await task.value == .problem(.loginCancelled))
        #expect(!configIssues(.claudeAgent, home: world.home).isEmpty)
        #expect(world.state.withLock { $0.logins } == 0)
        #expect(!FileManager.default.fileExists(atPath: providerConfigBackupRoot(.claudeAgent, home: world.home).path))
    }

    @Test("Fix right after the check prepares the provider and fixes without asking again", .timeLimit(.minutes(1)))
    func fixAfterInspect() async throws {
        let world = try World()
        defer { world.remove() }
        try world.writeClaudeKey()
        let onboarding = world.onboarding()
        let target = OnboardingTarget.agent(.claudeAgent)
        guard case .needsFix = onboarding.inspect(target) else { Issue.record("inspect should ask to fix"); return }
        #expect(await onboarding.applyFix(target, onChange: world.record) == .connected)
        #expect(world.labels == ["fixing", "waitingForLogin"])
        #expect(world.state.withLock { ($0.setupCalls, $0.logins) } == (1, 1))
        #expect(configIssues(.claudeAgent, home: world.home).isEmpty)
    }

    @Test("Fix changes only what was shown and asks about an issue that appeared after", .timeLimit(.minutes(1)))
    func fixOnlyWhatWasShown() async throws {
        let world = try World()
        defer { world.remove() }
        try world.writeClaudeKey()
        let onboarding = world.onboarding()
        let target = OnboardingTarget.agent(.claudeAgent)
        guard case .needsFix = await onboarding.connect(target, onChange: world.record) else { Issue.record("expected a question"); return }
        try world.writeClaudeKey(#"{"apiKeyHelper":"invented","env":{"ANTHROPIC_API_KEY":"invented"}}"#)
        let helper = ConfigIssue.jsonKey(.claudeAgent, file: world.claudeSettings, path: ["apiKeyHelper"])
        #expect(await onboarding.applyFix(target, onChange: world.record) == .needsFix([helper]))
        #expect(configIssues(.claudeAgent, home: world.home) == [helper])
        #expect(world.state.withLock { $0.logins } == 0)
        // Confirming the new one fixes it too and signs in.
        #expect(await onboarding.applyFix(target, onChange: world.record) == .connected)
        #expect(configIssues(.claudeAgent, home: world.home).isEmpty)
    }

    @Test("A key sign-in confirmed earlier that comes back is signed out again before the sign-in", .timeLimit(.minutes(1)))
    func confirmedKeyLoginComesBack() async throws {
        let world = try World()
        defer { world.remove() }
        world.state.withLock { $0.keyLogin = true }
        let onboarding = world.onboarding(fakeFix: true)
        let target = OnboardingTarget.agent(.codex)
        #expect(await onboarding.connect(target, onChange: world.record) == .needsFix([.loginUsesKey(.codex)]))
        #expect(await onboarding.applyFix(target, onChange: world.record) == .connected)

        world.state.withLock { $0.keyLogin = true; $0.signedIn = false }
        #expect(await onboarding.retry(target, onChange: world.record) == .connected)
        #expect(world.state.withLock { $0.fixes } == [[.loginUsesKey(.codex)], [.loginUsesKey(.codex)]])
        #expect(world.state.withLock { $0.logins } == 2)
    }

    @Test("Every agent is an onboarding target, then GitHub")
    func targets() {
        #expect(OnboardingTarget.all == [.agent(.claudeAgent), .agent(.codex), .agent(.antigravity), .github])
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

    @Test("The onboarding core never sends anyone to a shell or a package manager")
    func noTechnicalWords() throws {
        let source = try sourceLines("Sources/CherryCore/Onboarding.swift").joined(separator: "\n")
        for word in ["Terminal", "npm", "Homebrew"] { #expect(!source.contains(word)) }
    }

    @Test("Onboarding view strings use the app bundle")
    func localizedView() throws {
        let lines = try sourceLines("Sources/CherryFlow/OnboardingView.swift")
        #expect(unlocalizedLiterals(in: lines).isEmpty)
        #expect(untranslatedSentences(in: lines, allow: "Onboarding").isEmpty)
    }
}
