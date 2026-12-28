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
        let window = ProviderSetupWindow.current ?? OnboardingWindow(host: self) { closed in
            if ProviderSetupWindow.current === closed { ProviderSetupWindow.current = nil }
        }
        ProviderSetupWindow.current = window
        window.show()
    }
}

/// What the Provider setup reads and saves: the app's own settings, or the test home's in `--onboarding-test`.
@MainActor
protocol OnboardingHost: AnyObject {
    var registeredOnboardingProviders: [AgentProvider] { get }
    func saveOnboarding(connected: [AgentProvider]) throws
}

extension AppModel: OnboardingHost {}

/// Keeps the Provider setup window alive while it is open; AppModel's extensions cannot hold stored properties.
@MainActor
private enum ProviderSetupWindow {
    static var current: OnboardingWindow?
}

@MainActor
@Observable
final class OnboardingSession {
    // One instance per session: the fixes confirmed here are forgotten when the window's session ends.
    private let onboarding: Onboarding
    private let host: any OnboardingHost
    /// Set in `--onboarding-test`: every part of the onboarding works on this test home.
    let testMode: OnboardingTestMode?
    private(set) var states: [OnboardingTarget: OnboardingState] = [:]
    /// What each provider last ended on, for Copy result in test mode.
    private var messages = OnboardingTestMessages()
    var lastMessage: String? { messages.last }
    private(set) var busy: Set<OnboardingTarget> = []
    private(set) var saveFailed = false
    private var allowsAntigravity: Bool
    @ObservationIgnored private var running: [OnboardingTarget: Task<Void, Never>] = [:]
    /// The checks `refresh` started; they run the CLIs' version and status commands.
    @ObservationIgnored private var inspections: [Task<Void, Never>] = []
    /// The onboarding window, where each sign-in window is placed.
    @ObservationIgnored weak var window: NSWindow?
    /// The sign-in window open for each target, kept alive until it reports how the sign-in ended.
    @ObservationIgnored private var logins: [OnboardingTarget: LoginWindowController] = [:]
    /// A problem the sign-in window reported itself, which says more than the step's own ending.
    @ObservationIgnored private var windowProblems: [OnboardingTarget: OnboardingProblem] = [:]
    /// Work from closed sessions that was cancelled but may still be finishing a step that already started.
    /// A reopened session waits for it, so the two never run at once.
    private static var unfinished: [Task<Void, Never>] = []

    init(host: any OnboardingHost, testMode: OnboardingTestMode? = nil) {
        self.host = host
        self.testMode = testMode
        onboarding = Onboarding.live(testMode: testMode)
        allowsAntigravity = host.registeredOnboardingProviders.contains(.antigravity)
    }

    /// Agents only: GitHub connected never unlocks Finish.
    var connected: [AgentProvider] { connectedAgents(states) }

    func refresh() {
        for target in OnboardingTarget.all where !busy.contains(target) {
            busy.insert(target)
            let onboarding = onboarding, consent = allowsAntigravity
            let check = Task {
                let state = await Task.detached {
                    onboarding.inspect(target, allowsAntigravity: consent)
                }.value
                states[target] = state
                note(state, for: target)
                busy.remove(target)
            }
            inspections.append(check)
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
        windowProblems[target] = nil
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
            let settled = onboardingState(after: final, windowProblem: windowProblems.removeValue(forKey: target))
            states[target] = settled
            note(settled, for: target)
        }
    }

    /// The window closed: stops every install, fix or sign-in still running. Cancelling the task stops its sign-in.
    func end() {
        for task in running.values { task.cancel() }
        // Cancelling each step stops its sign-in, and the sign-in window closes when its events end.
        Self.unfinished += running.values + inspections
        running = [:]
        inspections = []
    }

    /// Returns once every step and check started by any closed session has ended, with the commands it ran (a cancelled
    /// install finishes its current command first). Delete test data waits for this.
    func stopped() async {
        while let task = Self.unfinished.first {
            await task.value
            Self.unfinished.removeAll { $0 == task }
        }
    }

    /// Keeps the latest sentence the window showed for Copy result.
    private func note(_ state: OnboardingState, for target: OnboardingTarget) {
        messages.record(state, for: target)
    }

    private func update(_ state: OnboardingState, for target: OnboardingTarget) {
        states[target] = state
        if case let .waitingForLogin(login) = state { showLogin(login, for: target) }
    }

    /// Opens the official sign-in page in a window next to the onboarding. It closes by itself on Connected or a problem;
    /// the step running the sign-in settles the state, and a problem the window saw itself replaces the step's vaguer one.
    private func showLogin(_ login: LoginSession, for target: OnboardingTarget) {
        guard let window else {
            // No window to place it next to: stop the sign-in instead of leaving it running unseen.
            login.cancel()
            return
        }
        let controller = LoginWindowController(target: target.loginTarget, ephemeral: testMode != nil)
        logins[target] = controller
        controller.present(events: login.events, anchor: window, cancel: login.cancel) { [weak self, weak controller] outcome in
            guard let self else { return }
            if let controller, self.logins[target] === controller { self.logins[target] = nil }
            if case .problem(let problem) = outcome {
                self.windowProblems[target] = problem
                login.cancel()
            }
        }
    }

    func finish() -> Bool {
        guard !onboardingNeeded(connected: connected) else { return false }
        do {
            try host.saveOnboarding(connected: connected)
            return true
        } catch {
            saveFailed = true
            return false
        }
    }
}

private extension OnboardingTarget {
    var loginTarget: LoginTarget {
        switch self {
        case .agent(let provider): .agent(provider)
        case .github: .github
        }
    }
}

@MainActor
final class OnboardingWindow {
    private let session: OnboardingSession
    private let window: NSWindow
    private var closeObserver: NSObjectProtocol?

    init(host: any OnboardingHost, testMode: OnboardingTestMode? = nil, closed: @escaping @MainActor (OnboardingWindow) -> Void) {
        session = OnboardingSession(host: host, testMode: testMode)
        window = NSWindow(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = String(localized: "Provider setup", table: "Onboarding", bundle: .cherry)
        if testMode != nil { window.isRestorable = false }
        window.isReleasedWhenClosed = false
        window.contentViewController = NSHostingController(rootView: OnboardingView(session: session) { [weak window] in
            window?.close()
        })
        window.center()
        session.window = window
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

    /// Returns once the work of this and every other closed session has ended.
    func stopped() async {
        await session.stopped()
    }

    func show() {
        session.refresh()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }
}
