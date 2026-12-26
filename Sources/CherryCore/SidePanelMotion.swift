/// CF-595: how a panel on the window's trailing edge (the chat, the open card) comes in and goes out.
public enum SidePanelMotion: Equatable, Sendable {
    /// Slides in from the trailing edge while it fades.
    case slideFromTrailing
    /// Only fades, with no movement.
    case fade
}

/// Reduce Motion turns the slide into a plain fade.
public func sidePanelMotion(reduceMotion: Bool) -> SidePanelMotion { reduceMotion ? .fade : .slideFromTrailing }
