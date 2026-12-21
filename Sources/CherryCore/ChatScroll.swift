import Foundation

// CF-505: keeps the chat positioned on its latest messages when opened, reopened, or once messages finish loading.

/// What the scroll rule needs from one turn: its id, whether it is still waiting, and whether its reply loaded.
public struct ChatScrollTurn: Equatable, Sendable {
    public var id: String
    public var pending: Bool
    public var answerLength: Int
    public var blockCount: Int
    public var proposalCount: Int
    public var problemLength: Int

    public init(
        id: String,
        pending: Bool,
        answerLength: Int = 0,
        blockCount: Int = 0,
        proposalCount: Int = 0,
        problemLength: Int = 0
    ) {
        self.id = id
        self.pending = pending
        self.answerLength = answerLength
        self.blockCount = blockCount
        self.proposalCount = proposalCount
        self.problemLength = problemLength
    }

    /// True once the turn carries any rendered reply content.
    public var hasReply: Bool {
        answerLength > 0 || blockCount > 0 || proposalCount > 0 || problemLength > 0
    }
}

/// The chat state as the scroll rule sees it.
public struct ChatScrollSnapshot: Equatable, Sendable {
    public var isPresented: Bool
    public var sessionID: String?
    public var turns: [ChatScrollTurn]
    public var working: Bool

    public init(
        isPresented: Bool,
        sessionID: String? = nil,
        turns: [ChatScrollTurn] = [],
        working: Bool = false
    ) {
        self.isPresented = isPresented
        self.sessionID = sessionID
        self.turns = turns
        self.working = working
    }

    /// True when the conversation has messages or a thinking indicator to position at the bottom.
    public var hasContent: Bool {
        !turns.isEmpty || working
    }
}

extension ChatSession {
    /// Snapshot of the conversation for scroll positioning. Proposal apply states are left out so pressing Apply
    /// on an older turn never pulls the user away from it.
    public func scrollSnapshot(isPresented: Bool) -> ChatScrollSnapshot {
        ChatScrollSnapshot(
            isPresented: isPresented,
            sessionID: id,
            turns: turns.map { turn in
                let answer = turn.answer?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let problem = turn.problem?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                return ChatScrollTurn(
                    id: turn.id,
                    pending: turn.pending,
                    answerLength: answer.count,
                    blockCount: turn.blocks?.count ?? 0,
                    proposalCount: turn.proposals.count,
                    problemLength: problem.count
                )
            },
            working: working
        )
    }
}

/// How the chat scroll view should react to opening, reopening, loaded messages, or deferred layout passes.
public enum ChatScrollAction: Equatable, Sendable {
    /// Leave the current scroll offset alone.
    case none
    /// Jump straight to the bottom with no animation (on open, reopen, loaded conversation, or Reduce Motion).
    case jumpToBottom
    /// Smoothly scroll to the bottom as a live message or reply arrives.
    case animateToBottom
}

/// The scroll view's container, content height, maximum offset, and bottom gap,
/// used to re-align after deferred layout passes and return transitions.
public struct ChatScrollViewport: Equatable, Sendable {
    public var containerHeight: Double
    public var contentHeight: Double
    public var maxOffsetY: Double
    public var distanceFromBottom: Double?

    public init(
        containerHeight: Double,
        contentHeight: Double,
        maxOffsetY: Double = 0,
        distanceFromBottom: Double? = nil
    ) {
        self.containerHeight = containerHeight
        self.contentHeight = contentHeight
        self.maxOffsetY = maxOffsetY
        self.distanceFromBottom = distanceFromBottom
    }

    /// True when the viewport is measured and its content is taller than the visible area.
    public var overflows: Bool {
        containerHeight > 0 && contentHeight > containerHeight
    }

    /// True when the scroll offset is already resting at the bottom within half a point.
    public var isAtBottom: Bool {
        guard let distanceFromBottom else { return false }
        return distanceFromBottom <= 0.5
    }
}

/// Tracks when the chat needs to position at its latest messages across opens, reopens, asynchronous loads,
/// and deferred layout passes, while yielding immediately when the user scrolls.
public struct ChatScrollTracker: Equatable, Sendable {
    private var lastSnapshot: ChatScrollSnapshot?
    private var lastViewport: ChatScrollViewport?
    /// True after opening/reopening while empty or still loading, until loaded turns are positioned.
    public private(set) var awaitingInitialMessages = false
    /// True while a recent open, load, or new message is pinning to the bottom through layout settles.
    public private(set) var isPinningToBottom = false
    /// Whether deferred layout re-alignment during the active pin should animate.
    private var pinAnimated = false

    public init() {}

    /// Called when the chat panel appears (initial open or reopen after closing).
    public mutating func appear(_ snapshot: ChatScrollSnapshot) -> ChatScrollAction {
        lastSnapshot = snapshot
        lastViewport = nil
        guard snapshot.isPresented else {
            awaitingInitialMessages = false
            isPinningToBottom = false
            pinAnimated = false
            return .none
        }
        awaitingInitialMessages = snapshot.turns.isEmpty
        if snapshot.hasContent {
            isPinningToBottom = true
            pinAnimated = false
            return .jumpToBottom
        }
        isPinningToBottom = false
        pinAnimated = false
        return .none
    }

    /// Called when the chat's visibility, session id, turns, or working state changes.
    public mutating func update(_ snapshot: ChatScrollSnapshot, reduceMotion: Bool) -> ChatScrollAction {
        guard let old = lastSnapshot else {
            return appear(snapshot)
        }
        guard old != snapshot else { return .none }
        lastSnapshot = snapshot

        guard snapshot.isPresented else {
            awaitingInitialMessages = false
            isPinningToBottom = false
            pinAnimated = false
            return .none
        }

        // Returning to a chat that was covered by another flow (for example New Feature or Add project).
        if !old.isPresented {
            lastViewport = nil
            awaitingInitialMessages = snapshot.turns.isEmpty
            if snapshot.hasContent {
                isPinningToBottom = true
                pinAnimated = false
                return .jumpToBottom
            }
            isPinningToBottom = false
            pinAnimated = false
            return .none
        }

        // New chat cleared the conversation.
        if !snapshot.hasContent {
            awaitingInitialMessages = true
            isPinningToBottom = false
            pinAnimated = false
            return .none
        }

        let switchedSession = old.sessionID != nil && snapshot.sessionID != nil && old.sessionID != snapshot.sessionID
        let replacedTurns = !old.turns.isEmpty && !snapshot.turns.isEmpty && old.turns.first?.id != snapshot.turns.first?.id
        let loadedInitial = awaitingInitialMessages && snapshot.turns.contains(where: { !$0.pending })

        if switchedSession || replacedTurns || loadedInitial {
            awaitingInitialMessages = false
            isPinningToBottom = true
            pinAnimated = false
            return .jumpToBottom
        }

        guard old.turns != snapshot.turns || old.working != snapshot.working else {
            return .none
        }

        if !snapshot.turns.isEmpty {
            awaitingInitialMessages = false
        }
        isPinningToBottom = true
        pinAnimated = !reduceMotion
        return reduceMotion ? .jumpToBottom : .animateToBottom
    }

    /// Called when the scroll view's container, content height, or bottom gap changes during layout.
    public mutating func viewportChanged(_ viewport: ChatScrollViewport, reduceMotion: Bool) -> ChatScrollAction {
        let previous = lastViewport
        guard previous != viewport else { return .none }
        lastViewport = viewport
        guard isPinningToBottom,
              lastSnapshot?.isPresented == true,
              lastSnapshot?.hasContent == true,
              viewport.overflows,
              !viewport.isAtBottom else {
            return .none
        }
        if pinAnimated && !reduceMotion {
            let layoutChanged = previous?.containerHeight != viewport.containerHeight
                || previous?.contentHeight != viewport.contentHeight
                || previous?.maxOffsetY != viewport.maxOffsetY
            return layoutChanged ? .animateToBottom : .none
        }
        return .jumpToBottom
    }

    /// Called when the user scrolls manually so the view never fights their scroll position.
    public mutating func userDidScroll() {
        if lastSnapshot?.turns.isEmpty == false {
            awaitingInitialMessages = false
        }
        isPinningToBottom = false
        pinAnimated = false
    }

    /// Called once the brief layout-settle window after an open or message update finishes.
    public mutating func finishPinning() {
        isPinningToBottom = false
        pinAnimated = false
    }
}
