import Foundation

// CF-601: the AI step of the first run, with no UI. Plain names for each AI, connected ones first, and one plain
// phrase per OnboardingState. Onboarding's own failure text names Terminal and tools, so it is never shown here (S1).
// Text lives in FirstRunAI.xcstrings.

/// One AI the person can pick on the AI step.
public struct FirstRunAIChoice: Equatable, Sendable, Identifiable {
    public let provider: AgentProvider
    /// The name people know: ChatGPT, Claude or Gemini.
    public let label: String
    /// Already connected, so picking it goes straight on.
    public let ready: Bool
    /// "Ready to use" when `ready`, otherwise nil.
    public let status: String?

    public var id: String { provider.rawValue }
}

/// Providers whose one-click connect (CF-578) and in-app sign-in window (CF-577) are on this branch. Neither has
/// merged here yet, so it is empty and only AIs already connected are offered. Antigravity never belongs here:
/// its terms are not shown, accepted or skipped in the first run.
public let firstRunAIConnectable: Set<AgentProvider> = []

/// The order the step lists AIs in: ChatGPT first, as the one a new person most likely has.
private let firstRunAIOrder: [AgentProvider] = [.codex, .claudeAgent, .antigravity]

/// The name people know for each AI. Brand names, the same in every language.
public func firstRunAILabel(_ provider: AgentProvider) -> String {
    switch provider {
    case .codex: "ChatGPT"
    case .claudeAgent: "Claude"
    case .antigravity: "Gemini"
    }
}

/// The choices for the AI step. Connected AIs come first, marked "Ready to use"; then the ones this branch can
/// connect in one click. Gemini shows only when it is connected. A provider with no state counts as not connected.
public func firstRunAIChoices(
    states: [AgentProvider: OnboardingState], connectable: Set<AgentProvider> = firstRunAIConnectable
) -> [FirstRunAIChoice] {
    let connected = firstRunAIOrder.filter { states[$0] == .connected }
    let others = firstRunAIOrder.filter { states[$0] != .connected && $0 != .antigravity && connectable.contains($0) }
    let ready = coreText("Ready to use", table: "FirstRunAI")
    return connected.map { FirstRunAIChoice(provider: $0, label: firstRunAILabel($0), ready: true, status: ready) }
        + others.map { FirstRunAIChoice(provider: $0, label: firstRunAILabel($0), ready: false, status: nil) }
}

/// One plain phrase for each state. The text inside `.failed` comes from Onboarding and may name Terminal or a tool,
/// so it is dropped.
public func firstRunAIMessage(_ state: OnboardingState) -> String {
    switch state {
    case .needsConsent: firstRunAINotPreparable
    case .notFound: coreText("We couldn't find this AI on your Mac yet.", table: "FirstRunAI")
    case .installing: coreText("Getting this AI ready. This can take a few minutes.", table: "FirstRunAI")
    case .needsLogin: coreText("Sign in to your account to continue.", table: "FirstRunAI")
    case .loggingIn: coreText("Finish signing in in the window that opened.", table: "FirstRunAI")
    case .connected: coreText("Ready to use", table: "FirstRunAI")
    case .tooOld: coreText("This AI needs an update before you can use it.", table: "FirstRunAI")
    case .apiKeyOnly: coreText("This AI is tied to a developer account. Sign in with your usual account.", table: "FirstRunAI")
    case .failed: coreText("Something went wrong while getting this AI ready.", table: "FirstRunAI")
    }
}

/// The button shown with every phrase that is not "Ready to use".
public var firstRunAIRetry: String { coreText("Try again", table: "FirstRunAI") }

/// For an AI this branch cannot connect in one click and that is not connected yet.
public var firstRunAINotPreparable: String { coreText("This AI can't be prepared here yet.", table: "FirstRunAI") }

/// Whether a connected AI may still save the choice and move on: only while the first run is open on the AI step.
/// A check that ends after Back or Close does nothing.
public func firstRunAIMayFinish(open: Bool, step: FirstRunStep?) -> Bool {
    open && step == .ai
}

/// The AIs to save to settings once `chosen` is connected: every AI read as connected, the chosen one, and every AI
/// already registered whose state is not known yet (still being read, never read, or the read failed). A check that
/// has not finished never drops an AI saved before.
public func firstRunAIProvidersToSave(
    chosen: AgentProvider, states: [AgentProvider: OnboardingState], registered: [AgentProvider], pending: Set<AgentProvider>
) -> [AgentProvider] {
    AgentProvider.allCases.filter { provider in
        if provider == chosen || states[provider] == .connected { return true }
        guard registered.contains(provider) else { return false }
        if pending.contains(provider) { return true }
        switch states[provider] {
        case nil, .failed: return true
        default: return false
        }
    }
}
