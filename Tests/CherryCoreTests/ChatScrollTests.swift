import Foundation
import Testing
@testable import CherryCore

/// CF-505: opening, reopening, or finishing a message load positions the chat at its latest messages.
@Suite struct ChatScrollTests {
    private let context = ChatScreenContext(screen: "Board", project: "Storefront", card: "CF-12")

    private func answeredTurn(id: String, question: String = "Why?", answer: String = "Because.") -> ChatTurn {
        ChatTurn(id: id, question: question, context: context, answer: answer, pending: false)
    }

    @Test("CF-505 AC1 opening a conversation with messages jumps straight to the bottom") func openWithMessages() {
        let chat = ChatSession(
            id: "sess-1",
            turns: [answeredTurn(id: "t1"), answeredTurn(id: "t2"), answeredTurn(id: "t3")]
        )
        var tracker = ChatScrollTracker()

        #expect(tracker.appear(chat.scrollSnapshot(isPresented: true)) == .jumpToBottom)
        #expect(tracker.isPinningToBottom)
        #expect(!tracker.awaitingInitialMessages)

        // Deferred layout passes keep the view aligned at the bottom without animating.
        #expect(tracker.viewportChanged(ChatScrollViewport(containerHeight: 500, contentHeight: 1200), reduceMotion: false) == .jumpToBottom)
        #expect(tracker.viewportChanged(ChatScrollViewport(containerHeight: 500, contentHeight: 1450), reduceMotion: false) == .jumpToBottom)
        // Repeating the same viewport does nothing.
        #expect(tracker.viewportChanged(ChatScrollViewport(containerHeight: 500, contentHeight: 1450), reduceMotion: false) == .none)
    }

    @Test("CF-505 AC1 opening an empty chat does not scroll until messages arrive") func openEmpty() {
        let chat = ChatSession()
        var tracker = ChatScrollTracker()

        #expect(tracker.appear(chat.scrollSnapshot(isPresented: true)) == .none)
        #expect(!tracker.isPinningToBottom)
        #expect(tracker.awaitingInitialMessages)
        #expect(tracker.viewportChanged(ChatScrollViewport(containerHeight: 500, contentHeight: 120), reduceMotion: false) == .none)
    }

    @Test("CF-505 AC2 closing and reopening a conversation returns to the latest messages") func reopenAfterClose() {
        let chat = ChatSession(
            id: "sess-1",
            turns: [answeredTurn(id: "t1"), answeredTurn(id: "t2")]
        )
        var firstOpen = ChatScrollTracker()
        #expect(firstOpen.appear(chat.scrollSnapshot(isPresented: true)) == .jumpToBottom)
        firstOpen.userDidScroll()
        #expect(!firstOpen.isPinningToBottom)

        // Closing destroys ChatPanel and reopening starts a fresh tracker at the bottom again.
        var reopened = ChatScrollTracker()
        #expect(reopened.appear(chat.scrollSnapshot(isPresented: true)) == .jumpToBottom)
        #expect(reopened.isPinningToBottom)
    }

    @Test("CF-505 AC2 returning to a covered chat jumps back to the latest messages") func returnFromHiddenOverlay() {
        let chat = ChatSession(
            id: "sess-1",
            turns: [answeredTurn(id: "t1"), answeredTurn(id: "t2")]
        )
        var tracker = ChatScrollTracker()
        #expect(tracker.appear(chat.scrollSnapshot(isPresented: true)) == .jumpToBottom)
        #expect(tracker.viewportChanged(ChatScrollViewport(containerHeight: 500, contentHeight: 1600), reduceMotion: false) == .jumpToBottom)
        tracker.userDidScroll()

        // Covered by New Feature or Add project.
        #expect(tracker.update(chat.scrollSnapshot(isPresented: false), reduceMotion: false) == .none)
        #expect(!tracker.isPinningToBottom)

        // Returning restores bottom positioning even if the viewport height is the same as before.
        #expect(tracker.update(chat.scrollSnapshot(isPresented: true), reduceMotion: false) == .jumpToBottom)
        #expect(tracker.isPinningToBottom)
        #expect(tracker.viewportChanged(ChatScrollViewport(containerHeight: 500, contentHeight: 1600), reduceMotion: false) == .jumpToBottom)
    }

    @Test("CF-505 AC2 switching to another conversation with messages jumps to the bottom") func switchConversation() {
        let first = ChatSession(id: "sess-1", turns: [answeredTurn(id: "t1")])
        let second = ChatSession(id: "sess-2", turns: [answeredTurn(id: "t2"), answeredTurn(id: "t3")])
        var tracker = ChatScrollTracker()
        #expect(tracker.appear(first.scrollSnapshot(isPresented: true)) == .jumpToBottom)
        tracker.finishPinning()

        #expect(tracker.update(second.scrollSnapshot(isPresented: true), reduceMotion: false) == .jumpToBottom)
        #expect(tracker.isPinningToBottom)
    }

    @Test("CF-505 AC3 messages finishing load after opening jump straight to the bottom") func loadedAfterOpening() {
        var chat = ChatSession()
        var tracker = ChatScrollTracker()
        #expect(tracker.appear(chat.scrollSnapshot(isPresented: true)) == .none)
        #expect(tracker.awaitingInitialMessages)

        // Conversation finishes loading asynchronously while the chat is already open.
        chat.id = "sess-loaded"
        chat.turns = [answeredTurn(id: "t1"), answeredTurn(id: "t2"), answeredTurn(id: "t3")]
        #expect(tracker.update(chat.scrollSnapshot(isPresented: true), reduceMotion: false) == .jumpToBottom)
        #expect(!tracker.awaitingInitialMessages)
        #expect(tracker.isPinningToBottom)

        // Once the loaded turns finish measuring and overflow the scroll view, layout settles at the bottom.
        #expect(tracker.viewportChanged(ChatScrollViewport(containerHeight: 500, contentHeight: 1800), reduceMotion: false) == .jumpToBottom)
    }

    @Test("CF-505 AC3 opening while loading and receiving loaded messages positions at the bottom") func openWhileLoadingThenLoaded() {
        var chat = ChatSession(working: true)
        var tracker = ChatScrollTracker()
        #expect(tracker.appear(chat.scrollSnapshot(isPresented: true)) == .jumpToBottom)
        #expect(tracker.awaitingInitialMessages)
        tracker.finishPinning()

        // A stray scroll tick before messages arrive does not cancel initial bottom positioning.
        tracker.userDidScroll()
        #expect(tracker.awaitingInitialMessages)

        chat.id = "sess-loaded"
        chat.turns = [answeredTurn(id: "t1"), answeredTurn(id: "t2")]
        chat.working = false
        #expect(tracker.update(chat.scrollSnapshot(isPresented: true), reduceMotion: false) == .jumpToBottom)
        #expect(!tracker.awaitingInitialMessages)
        #expect(tracker.isPinningToBottom)
    }

    @Test("CF-505 AC3 a pending turn finishing its answer scrolls to the bottom and follows layout growth") func pendingAnswerFinishes() {
        var chat = ChatSession(id: "sess-1", turns: [answeredTurn(id: "t1")])
        var tracker = ChatScrollTracker()
        #expect(tracker.appear(chat.scrollSnapshot(isPresented: true)) == .jumpToBottom)
        tracker.finishPinning()

        // User asks a follow-up question.
        _ = chat.begin("What changed?", context: context)
        #expect(tracker.update(chat.scrollSnapshot(isPresented: true), reduceMotion: false) == .animateToBottom)
        tracker.finishPinning()

        // The answer arrives on a copy and replaces `chat`, keeping the same turn count.
        var copy = chat
        copy.finish(ChatTurn(
            question: "What changed?",
            context: context,
            answer: "Here is the detailed explanation.",
            blocks: [.note("Detail")],
            proposals: []
        ))
        copy.working = false
        chat = copy

        #expect(tracker.update(chat.scrollSnapshot(isPresented: true), reduceMotion: false) == .animateToBottom)
        #expect(tracker.isPinningToBottom)
        #expect(tracker.viewportChanged(ChatScrollViewport(containerHeight: 500, contentHeight: 1950), reduceMotion: false) == .animateToBottom)
    }

    @Test("CF-505 sending in an empty chat animates, and Reduce Motion uses jumpToBottom") func sendAndReduceMotion() {
        var chat = ChatSession()
        var tracker = ChatScrollTracker()
        #expect(tracker.appear(chat.scrollSnapshot(isPresented: true)) == .none)

        _ = chat.begin("First question?", context: context)
        #expect(tracker.update(chat.scrollSnapshot(isPresented: true), reduceMotion: false) == .animateToBottom)
        tracker.finishPinning()

        chat.finish(ChatTurn(question: "First question?", context: context, answer: "Answer."))
        chat.working = false
        #expect(tracker.update(chat.scrollSnapshot(isPresented: true), reduceMotion: true) == .jumpToBottom)
        #expect(tracker.viewportChanged(ChatScrollViewport(containerHeight: 500, contentHeight: 900), reduceMotion: true) == .jumpToBottom)
    }

    @Test("CF-505 applying a proposal or resizing after settle does not hijack manual scroll") func respectsUserScrollAndApply() {
        let proposal = ChatProposal(id: "p1", kind: .editTitle, card: "CF-12", before: "Old", after: "New", why: "Clearer")
        let snapshot = CardSnapshot(card: "CF-12", title: "Old", desc: "", list: .toDo)
        let item = ChatProposalItem(checked: CheckedProposal(proposal: proposal, snapshot: snapshot))
        var chat = ChatSession(
            id: "sess-1",
            turns: [ChatTurn(id: "t1", question: "Rename it?", context: context, answer: "Sure.", proposals: [item])]
        )

        var tracker = ChatScrollTracker()
        #expect(tracker.appear(chat.scrollSnapshot(isPresented: true)) == .jumpToBottom)

        // Manual scroll cancels pinning immediately.
        tracker.userDidScroll()
        #expect(!tracker.isPinningToBottom)
        #expect(tracker.viewportChanged(ChatScrollViewport(containerHeight: 500, contentHeight: 1400), reduceMotion: false) == .none)

        // Applying or finishing a proposal does not change scrollSnapshot and does not pull the user down.
        _ = chat.apply("p1", current: snapshot)
        #expect(tracker.update(chat.scrollSnapshot(isPresented: true), reduceMotion: false) == .none)
        chat.finished("p1", ok: true, message: "")
        #expect(tracker.update(chat.scrollSnapshot(isPresented: true), reduceMotion: false) == .none)
    }

    @Test("CF-505 non-overflowing content and New chat do not scroll") func shortContentAndNewChat() {
        var chat = ChatSession(id: "sess-1", turns: [answeredTurn(id: "t1")])
        var tracker = ChatScrollTracker()
        #expect(tracker.appear(chat.scrollSnapshot(isPresented: true)) == .jumpToBottom)
        #expect(tracker.viewportChanged(ChatScrollViewport(containerHeight: 500, contentHeight: 220), reduceMotion: false) == .none)

        chat.newChat()
        #expect(tracker.update(chat.scrollSnapshot(isPresented: true), reduceMotion: false) == .none)
        #expect(!tracker.isPinningToBottom)
        #expect(tracker.awaitingInitialMessages)
    }

    @Test("CF-505 viewportChanged re-aligns when short of bottom and stays quiet once at bottom") func viewportBottomGap() {
        let chat = ChatSession(id: "sess-1", turns: [answeredTurn(id: "t1"), answeredTurn(id: "t2")])
        var tracker = ChatScrollTracker()
        #expect(tracker.appear(chat.scrollSnapshot(isPresented: true)) == .jumpToBottom)

        // Still 33 pt short of the bottom after layout: must jump again.
        let short = ChatScrollViewport(containerHeight: 700, contentHeight: 4200, maxOffsetY: 3500, distanceFromBottom: 33)
        #expect(tracker.viewportChanged(short, reduceMotion: false) == .jumpToBottom)

        // Settled at the bottom: no redundant scroll.
        let settled = ChatScrollViewport(containerHeight: 700, contentHeight: 4200, maxOffsetY: 3500, distanceFromBottom: 0)
        #expect(tracker.viewportChanged(settled, reduceMotion: false) == .none)

        // Layout grows after return: must jump again to the new max offset.
        let grown = ChatScrollViewport(containerHeight: 700, contentHeight: 4346, maxOffsetY: 3646, distanceFromBottom: 146)
        #expect(tracker.viewportChanged(grown, reduceMotion: false) == .jumpToBottom)
    }

    @Test("CF-505 animated scroll does not restart on progress ticks when layout size is unchanged") func animatedProgressDoesNotRestart() {
        var chat = ChatSession(id: "sess-1", turns: [answeredTurn(id: "t1")])
        var tracker = ChatScrollTracker()
        #expect(tracker.appear(chat.scrollSnapshot(isPresented: true)) == .jumpToBottom)
        tracker.finishPinning()

        _ = chat.begin("Follow-up?", context: context)
        #expect(tracker.update(chat.scrollSnapshot(isPresented: true), reduceMotion: false) == .animateToBottom)

        // New turn increases content height: starts the animated scroll once.
        let grown = ChatScrollViewport(containerHeight: 700, contentHeight: 1400, maxOffsetY: 700, distanceFromBottom: 120)
        #expect(tracker.viewportChanged(grown, reduceMotion: false) == .animateToBottom)

        // Mid-animation progress ticks reduce distanceFromBottom without changing layout dimensions: do not restart animation.
        let midAnimation = ChatScrollViewport(containerHeight: 700, contentHeight: 1400, maxOffsetY: 700, distanceFromBottom: 60)
        #expect(tracker.viewportChanged(midAnimation, reduceMotion: false) == .none)

        // Another deferred block grows content height further: retargets cleanly.
        let grewAgain = ChatScrollViewport(containerHeight: 700, contentHeight: 1520, maxOffsetY: 820, distanceFromBottom: 180)
        #expect(tracker.viewportChanged(grewAgain, reduceMotion: false) == .animateToBottom)
    }
}
