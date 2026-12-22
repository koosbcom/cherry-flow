import Foundation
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

extension SessionCloneAppGlueTests {
    @Test func savedDraftKeepsItsCloneOwnerAndOnlyProtectsOpenPaths() throws {
        let key = SessionKey(kind: .interview, id: feature, repos: repos)
        let paths = sessionClonePlan(kind: key.kind, id: key.id, repos: key.repos)
        var draft = FeatureDraft(id: feature, project: "Shop", description: "Add a wishlist", at: noon)
        draft.sessionClones = DraftSessionClones(key: key, paths: paths)
        let saved = try JSONDecoder().decode(FeatureDraft.self, from: JSONEncoder().encode(draft))
        #expect(saved.sessionClones?.paths == paths)
        let active = openSessionKeys(drafts: [try #require(saved.cloneSessionAtLaunch)], conversations: [])
        #expect(sessionCloneActions(event: .appLaunched(open: active)) == [
            .sweep(prefixes: sessionClonePrefixes, active: paths.map(\.path.path))
        ])

        let removed = sessionCloneEvents(for: .planBecameCards(feature)).flatMap {
            sessionCloneActions(event: $0, previousRepos: repos)
        }
        #expect(removed.contains(.remove(try #require(paths.first).path.path)))
        draft.archivedAt = noon
        #expect(draft.cloneSessionAtLaunch?.isOpen == false)
        draft.archivedAt = nil
        draft.phase = .created
        #expect(draft.cloneSessionAtLaunch?.isOpen == false)
    }

    @Test func appFilesLocalizeTheirLiterals() throws {
        let files = ["AppModel+SessionClones.swift", "AppModel.swift", "AppModel+Chat12.swift", "CherryFlowApp.swift"]
        for file in files {
            let lines = try sourceLines("Sources/CherryFlow/\(file)")
            #expect(unlocalizedLiterals(in: lines).isEmpty, "\(file)")
            let machineReadTable = file == "CherryFlowApp.swift" ? "Shell" : "AppMessages"
            #expect(untranslatedSentences(in: lines, allow: machineReadTable).isEmpty, "\(file)")
        }
    }
}
