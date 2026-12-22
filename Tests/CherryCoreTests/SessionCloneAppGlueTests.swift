import Testing
@testable import CherryCore

@Suite struct SessionCloneAppGlueTests {
    private let repos = ["acme/shop"]
    private let feature = "draft-1"
    private let chat = "chat-1"

    @Test func interviewStartsWithProjectRepos() {
        #expect(sessionCloneEvent(for: .interviewStarted(feature, repos)) == .started(.interview, feature, repos))
    }

    @Test func plannerStartsWithProjectRepos() {
        #expect(sessionCloneEvent(for: .plannerStarted(feature, repos)) == .started(.planner, feature, repos))
    }

    @Test func cardsAndDiscardEndBothFeatureSessions() {
        let ended: [SessionCloneEvent] = [.ended(.planner, feature), .ended(.interview, feature)]
        #expect(sessionCloneEvents(for: .planBecameCards(feature)) == ended)
        #expect(sessionCloneEvents(for: .draftDiscarded(feature)) == ended)
    }

    @Test func panelCloseKeepsTheConversationOpen() {
        #expect(sessionCloneEvent(for: .chatOpened(chat, repos)) == .started(.chat, chat, repos))
        #expect(sessionCloneEvent(for: .chatPanelClosed) == nil)
        #expect(sessionCloneEvent(for: .chatEnded(chat)) == .ended(.chat, chat))
    }

    @Test func changingChatProjectReplacesTheRepos() {
        #expect(sessionCloneEvent(for: .chatProjectChanged(chat, repos)) == .projectChanged(.chat, chat, repos))
    }

    @Test func launchKeepsOnlyOpenSessions() {
        let interview = SessionKey(kind: .interview, id: feature, repos: repos)
        let planner = SessionKey(kind: .planner, id: "draft-2", repos: repos)
        let conversation = SessionKey(kind: .chat, id: chat, repos: repos)
        let drafts = [OpenCloneSession(key: interview, isOpen: true), OpenCloneSession(key: planner, isOpen: true),
                      OpenCloneSession(key: .init(kind: .planner, id: "draft-3", repos: repos), isOpen: false)]
        let conversations = [OpenCloneSession(key: conversation, isOpen: true),
                             OpenCloneSession(key: .init(kind: .chat, id: "chat-2", repos: repos), isOpen: false)]
        #expect(openSessionKeys(drafts: drafts, conversations: conversations) == [interview, planner, conversation])
    }
}
