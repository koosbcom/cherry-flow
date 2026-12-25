import AppKit
import CherryCore
import SwiftUI

extension AppModel {
    var registeredOnboardingProviders: [AgentProvider] {
        (appSettings.connectedProviders ?? []).compactMap(AgentProvider.init(rawValue:))
    }

    func needsOnboarding() async -> Bool {
        let registered = registeredOnboardingProviders
        let onboarding = Onboarding.live()
        let connected = await withTaskGroup(of: AgentProvider?.self, returning: [AgentProvider].self) { group in
            for provider in registered {
                group.addTask {
                    onboarding.inspect(provider, allowsAntigravity: true) == .connected ? provider : nil
                }
            }
            var connected: [AgentProvider] = []
            for await provider in group { if let provider { connected.append(provider) } }
            return connected
        }
        return onboardingNeeded(connected: connected)
    }

    func saveOnboarding(connected: [AgentProvider]) throws {
        var settings = appSettings
        finishOnboarding(settings: &settings, connected: connected)
        if !sample { try persistAppSettingsFile(settings) }
        appSettings = settings
        writeOverrides()
    }

    func persistAppSettingsFile(_ settings: AppSettings) throws {
        try persistAppSettings(settings, at: settingsFile)
    }

    /// Opens the Provider setup window, reusing the one already open so there is only ever one.
    func showProviderSetup() {
        let window = ProviderSetupWindow.current ?? OnboardingWindow(model: self)
        ProviderSetupWindow.current = window
        window.show()
    }
}

/// Keeps the Provider setup window alive while it is open; AppModel's extensions cannot hold stored properties.
@MainActor
private enum ProviderSetupWindow {
    static var current: OnboardingWindow?
}

@MainActor
@Observable
final class OnboardingSession {
    private let onboarding = Onboarding.live()
    private let model: AppModel
    private(set) var states: [AgentProvider: OnboardingState] = [:]
    private(set) var busy: Set<AgentProvider> = []
    private(set) var saveFailed = false
    private var allowsAntigravity: Bool

    init(model: AppModel) {
        self.model = model
        allowsAntigravity = model.registeredOnboardingProviders.contains(.antigravity)
    }

    var connected: [AgentProvider] {
        AgentProvider.allCases.filter { states[$0] == .connected }
    }

    func refresh() {
        for provider in AgentProvider.allCases where !busy.contains(provider) {
            busy.insert(provider)
            let onboarding = onboarding, consent = allowsAntigravity
            Task {
                states[provider] = await Task.detached {
                    onboarding.inspect(provider, allowsAntigravity: consent)
                }.value
                busy.remove(provider)
            }
        }
    }

    func connect(_ provider: AgentProvider, acceptsTerms: Bool = false) {
        guard busy.insert(provider).inserted else { return }
        if provider == .antigravity && acceptsTerms { allowsAntigravity = true }
        Task {
            states[provider] = await onboarding.connect(provider, allowsAntigravity: allowsAntigravity) { state in
                await self.update(state, for: provider)
            }
            busy.remove(provider)
        }
    }

    private func update(_ state: OnboardingState, for provider: AgentProvider) {
        states[provider] = state
    }

    func finish() -> Bool {
        guard !onboardingNeeded(connected: connected) else { return false }
        do {
            try model.saveOnboarding(connected: connected)
            return true
        } catch {
            saveFailed = true
            return false
        }
    }
}

@MainActor
final class OnboardingWindow {
    private let session: OnboardingSession
    private let window: NSWindow

    init(model: AppModel) {
        session = OnboardingSession(model: model)
        window = NSWindow(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = String(localized: "Provider setup", table: "Onboarding", bundle: .cherry)
        window.isReleasedWhenClosed = false
        window.contentViewController = NSHostingController(rootView: OnboardingView(session: session) { [weak window] in
            window?.close()
        })
        window.center()
    }

    func show() {
        session.refresh()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }
}
