import Foundation

// CF-356: when the chat plays a sound, and how its messages move in. The app compares the chat before and after each change
// and plays what `chatSoundCues` returns, so one send and one finished answer each give exactly one sound.

/// A sound the chat plays.
public enum ChatSoundCue: String, Equatable, Sendable, CaseIterable {
    case sent
    case received

    /// The file in the app's resources, without its extension.
    public var resource: String {
        switch self {
        case .sent: "chat-send"
        case .received: "chat-receive"
        }
    }
}

/// What the sound rule needs from one turn: its id and whether the agent is still answering it.
public struct ChatTurnMark: Equatable, Sendable {
    public var id: String
    public var pending: Bool

    public init(id: String, pending: Bool) {
        self.id = id
        self.pending = pending
    }
}

extension ChatSession {
    /// The turns as the sound rule sees them.
    public var turnMarks: [ChatTurnMark] { turns.map { ChatTurnMark(id: $0.id, pending: $0.pending) } }
}

/// The sounds one change of the chat earns, at most one of each:
/// - `sent` when a turn that was not there before shows up waiting for its answer (the question just left);
/// - `received` when a turn that was waiting is still there and no longer waits (its answer arrived).
/// A turn dropped on failure, New chat, a proposal applied or the same turns read again play nothing, and muted plays nothing.
public func chatSoundCues(from old: [ChatTurnMark], to new: [ChatTurnMark], muted: Bool) -> [ChatSoundCue] {
    guard !muted, old != new else { return [] }
    let before = Dictionary(old.map { ($0.id, $0.pending) }, uniquingKeysWith: { a, _ in a })
    var cues: [ChatSoundCue] = []
    if new.contains(where: { $0.pending && before[$0.id] == nil }) { cues.append(.sent) }
    if new.contains(where: { !$0.pending && before[$0.id] == true }) { cues.append(.received) }
    return cues
}

/// How a new chat message comes in: sliding up while fading in, or only fading when Reduce Motion is on.
public enum ChatEntryMotion: Equatable, Sendable {
    case slide
    case fade
}

/// Reduce Motion turns every chat entry into a plain fade, with no movement.
public func chatEntryMotion(reduceMotion: Bool) -> ChatEntryMotion { reduceMotion ? .fade : .slide }

/// The defaults key that keeps the chat's sounds muted between launches.
public let chatSoundsMutedKey = "chatSoundsMuted"
