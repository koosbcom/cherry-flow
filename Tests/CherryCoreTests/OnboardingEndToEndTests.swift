import Foundation
import Synchronization
import Testing
@testable import CherryCore

@Suite struct OnboardingEndToEndTests {
    @Test("S1 missing CLI installs, opens subscription login, and fills the Settings rows")
    func installsAndConnects() async throws {
        let fixture = try OnboardingCLIFixture(mode: "signed-out")
        defer { fixture.remove() }
        let onboarding = fixture.onboarding
        let initial = AgentProvider.allCases.map { onboarding.inspect($0, allowsAntigravity: true) }
        #expect(initial == [.notFound, .notFound, .notFound])
        #expect(onboardingNeeded(connected: []))

        let changes = Mutex<[OnboardingState]>([])
        let badge = await onboarding.connect(.claudeAgent) { state in
            changes.withLock { $0.append(state) }
        }
        try #require(badge == .connected)
        #expect(changes.withLock { $0 } == [.installing, .needsLogin, .loggingIn])
        #expect(onboarding.inspect(.claudeAgent) == badge)
        #expect(FileManager.default.isExecutableFile(atPath: fixture.bin.appendingPathComponent("claude").path))
        let calls = try String(contentsOf: fixture.home.appendingPathComponent("claude.args"), encoding: .utf8)
        #expect(calls.contains("arg: auth\narg: login\n"))
        var state: [AgentProvider: OnboardingState] = [.claudeAgent: badge]
        state[.codex] = onboarding.inspect(.codex)
        let connected = AgentProvider.allCases.filter { state[$0] == .connected }
        #expect(!onboardingNeeded(connected: connected))
        let settings = try fixture.finish(connected)
        let rows = modelSettingsRows(settings.models, connectedProviders: settings.connectedProviders ?? [])
        #expect(rows.count == 11)
        #expect(rows.map(\.role) == ModelRole.allCases)
        for row in rows {
            let model = try #require(row.pick?.model)
            #expect(!String(reflecting: state).contains(model))
            #expect(row.pick?.provider == "claudeAgent")
            #expect(!row.fallbacks.isEmpty)
        }
    }

    @Test("S2 Codex alone supplies every Settings and dispatcher pick and reserve")
    func codexOnly() async throws {
        let fixture = try OnboardingCLIFixture(mode: "logged-in")
        defer { fixture.remove() }
        try FileManager.default.createDirectory(at: fixture.bin, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: fixture.scripts.appendingPathComponent("codex"), to: fixture.bin.appendingPathComponent("codex"))
        let onboarding = fixture.onboarding
        let connected = AgentProvider.allCases.filter { onboarding.inspect($0, allowsAntigravity: true) == .connected }
        try #require(connected == [.codex])
        let badge = await onboarding.connect(.codex) { _ in }
        #expect(badge == .connected)
        let settings = try fixture.finish(connected)
        let rows = modelSettingsRows(settings.models, connectedProviders: settings.connectedProviders ?? [])
        let overrides = dispatcherOverrides(settings: settings, projects: [:], vaultFolders: [:]) { _ in nil }
        let path = fixture.home.appendingPathComponent("dispatcher-overrides.json")
        try JSONEncoder().encode(overrides).write(to: path, options: .atomic)
        let saved = try JSONDecoder().decode(DispatcherOverrides.self, from: Data(contentsOf: path))
        #expect(rows.count == 11)
        #expect(saved.connectedProviders == ["codex"])
        for row in rows {
            #expect(row.providers == ["codex"])
            #expect(row.pick?.provider == "codex")
            #expect(row.fallbacks.map(\.provider) == ["codex"])
            #expect(saved.models?[row.role.rawValue]?.provider == "codex")
            #expect(saved.fallback[row.role.rawValue]?.map(\.provider) == ["codex"])
        }
    }
}

private struct OnboardingCLIFixture: Sendable {
    let home: URL
    let mode: String
    var bin: URL { home.appendingPathComponent(".local/bin") }
    var fixtures: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures")
    }
    var scripts: URL {
        fixtures.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures/fake-clis")
    }

    init(mode: String) throws {
        self.mode = mode
        home = FileManager.default.temporaryDirectory.appendingPathComponent("cf-onboarding-\(UUID())")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
    }

    var onboarding: Onboarding {
        Onboarding(
            runner: ProcessRunner(environment: [
                "HOME": home.path, "PATH": "/usr/bin:/bin", "FAKE_CLIS": scripts.path,
                "FAKE_FIXTURES": fixtures.path, "FAKE_LOG": home.path, "FAKE_MODE": mode,
            ]),
            locate: { provider in
                locateAgentCLI(provider, home: home.path, path: "") {
                    $0.hasPrefix(bin.path + "/") && FileManager.default.isExecutableFile(atPath: $0)
                }
            },
            installCommand: { [scripts.appendingPathComponent("install").path, $0.binary] },
            risks: { apiKeyRisks(provider: $0, home: home.path) },
            pause: { _ in try? await Task.sleep(for: .milliseconds(10)) }
        )
    }

    func finish(_ connected: [AgentProvider]) throws -> AppSettings {
        let path = home.appendingPathComponent("settings.json")
        var settings = AppSettings()
        finishOnboarding(settings: &settings, connected: connected)
        try JSONEncoder().encode(settings).write(to: path, options: .atomic)
        return try JSONDecoder().decode(AppSettings.self, from: Data(contentsOf: path))
    }

    func remove() { try? FileManager.default.removeItem(at: home) }
}
