// CF-390: the rules behind the proposal footer's animation, kept here so they can be tested without SwiftUI.

/// What the proposal footer shows on its trailing side.
public enum ChatApplyPhase: Equatable, Sendable {
    /// The Apply button, enabled or not (failed, refused and changed proposals keep it, disabled).
    case button
    case applying
    case applied
}

/// The footer's phase: Applying… while the proposal is being applied, Applied once it is, otherwise the button.
public func chatApplyPhase(state: ChatProposalState, applying: Bool) -> ChatApplyPhase {
    if applying || state == .applying { return .applying }
    if state == .applied { return .applied }
    return .button
}

/// How the footer swaps phases: a fade with a slight scale, or only a fade with Reduce Motion.
public enum ChatApplyMotion: Equatable, Sendable {
    case fadeAndScale
    case fade
}

public func chatApplyMotion(reduceMotion: Bool) -> ChatApplyMotion { reduceMotion ? .fade : .fadeAndScale }

/// The check pulses once, only when Applied arrives while the footer is on screen, and never with Reduce Motion.
public func chatApplyPulses(from old: ChatApplyPhase, to new: ChatApplyPhase, reduceMotion: Bool) -> Bool {
    !reduceMotion && old != .applied && new == .applied
}
