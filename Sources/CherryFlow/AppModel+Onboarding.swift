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
                    onboarding.inspect(.agent(provider), allowsAntigravity: true) == .connected ? provider : nil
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
    /// Closing the window ends its session, so reopening starts one with no confirmed fixes.
    func showProviderSetup() {
        let window = ProviderSetupWindow.current ?? OnboardingWindow(model: self) { closed in
            if ProviderSetupWindow.current === closed { ProviderSetupWindow.current = nil }
        }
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
    // One instance per session: the fixes confirmed here are forgotten when the window's session ends.
    private let onboarding = Onboarding.live()
    private let model: AppModel
    private(set) var states: [OnboardingTarget: OnboardingState] = [:]
    private(set) var busy: Set<OnboardingTarget> = []
    private(set) var saveFailed = false
    private var allowsAntigravity: Bool
    @ObservationIgnored private var running: [OnboardingTarget: Task<Void, Never>] = [:]
    /// Work from closed sessions that was cancelled but may still be finishing a step that already started.
    /// A reopened session waits for it, so the two never run at once.
    private static var unfinished: [Task<Void, Never>] = []

    init(model: AppModel) {
        self.model = model
        allowsAntigravity = model.registeredOnboardingProviders.contains(.antigravity)
    }

    /// Agents only: GitHub connected never unlocks Finish.
    var connected: [AgentProvider] { connectedAgents(states) }

    func refresh() {
        for target in OnboardingTarget.all where !busy.contains(target) {
            busy.insert(target)
            let onboarding = onboarding, consent = allowsAntigravity
            Task {
                states[target] = await Task.detached {
                    onboarding.inspect(target, allowsAntigravity: consent)
                }.value
                busy.remove(target)
            }
        }
    }

    /// A click on the provider. While the screen shows the fix question, the click is the confirmation; after a problem,
    /// it is Try again.
    func connect(_ target: OnboardingTarget, acceptsTerms: Bool = false) {
        if target == .agent(.antigravity) && acceptsTerms { allowsAntigravity = true }
        switch states[target] {
        case .needsFix?: return applyFix(target)
        case .problem?: return retry(target)
        default: break
        }
        run(target) { onboarding, consent, onChange in
            await onboarding.connect(target, allowsAntigravity: consent, onChange: onChange)
        }
    }

    /// The person clicked Fix: copy the settings, fix them, then sign in.
    func applyFix(_ target: OnboardingTarget) {
        run(target) { onboarding, consent, onChange in
            await onboarding.applyFix(target, allowsAntigravity: consent, onChange: onChange)
        }
    }

    /// Try again after a problem: starts over from the internet check.
    func retry(_ target: OnboardingTarget) {
        run(target) { onboarding, consent, onChange in
            await onboarding.retry(target, allowsAntigravity: consent, onChange: onChange)
        }
    }

    private func run(
        _ target: OnboardingTarget,
        _ step: @escaping @Sendable (Onboarding, Bool, @escaping @Sendable (OnboardingState) async -> Void) async -> OnboardingState
    ) {
        guard busy.insert(target).inserted else { return }
        let onboarding = onboarding, consent = allowsAntigravity
        let earlier = Self.unfinished
        running[target] = Task {
            for task in earlier { await task.value }
            Self.unfinished.removeAll { earlier.contains($0) }
            guard !Task.isCancelled else {
                busy.remove(target)
                return
            }
            let final = await step(onboarding, consent) { state in
                await self.update(state, for: target)
            }
            running[target] = nil
            busy.remove(target)
            guard !Task.isCancelled else { return }
            states[target] = final
        }
    }

    /// The window closed: stops every install, fix or sign-in still running. Cancelling the task stops its sign-in.
    func end() {
        for task in running.values { task.cancel() }
        Self.unfinished += running.values
        running = [:]
    }

    private func update(_ state: OnboardingState, for target: OnboardingTarget) {
        states[target] = state
        // Until the in-app sign-in window lands, the page opens in the default browser.
        // Codex and Antigravity open the browser themselves, so their page is not opened a second time.
        let opensItself = toolSource(target.provider?.managedTool ?? LoginTarget.github.tool).login?.opensSystemBrowser ?? false
        if case let .waitingForLogin(session) = state, !opensItself {
            Task {
                for await event in session.events {
                    switch event {
                    case .open(let page), .deviceCode(_, let page): NSWorkspace.shared.open(page)
                    case .connected, .problem: break
                    }
                }
            }
        }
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
    private var closeObserver: NSObjectProtocol?

    init(model: AppModel, closed: @escaping @MainActor (OnboardingWindow) -> Void) {
        session = OnboardingSession(model: model)
        window = NSWindow(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = String(localized: "Provider setup", table: "Onboarding", bundle: .cherry)
        window.isReleasedWhenClosed = false
        window.contentViewController = NSHostingController(rootView: OnboardingView(session: session) { [weak window] in
            window?.close()
        })
        window.center()
        closeObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: window, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.session.end()
                if let observer = self.closeObserver { NotificationCenter.default.removeObserver(observer) }
                closed(self)
            }
        }
    }

    func show() {
        session.refresh()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }
}
