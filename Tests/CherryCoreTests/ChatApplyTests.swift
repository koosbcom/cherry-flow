import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import CherryCore

@Suite struct ChatApplyTests {
    private let sampleTime = Date(timeIntervalSince1970: 1_765_000_000)

    private let standaloneContractDesc = """
    Type: build
    Repo: acme/shop · Path: Sources/Shop.swift · Spec: none
    Depends on: none
    Needs access: none

    ## Goal
    Keep checkout totals consistent.

    ## Acceptance criteria
    - `swift test` passes.

    ## Verify
    `swift test`
    """

    private func makeSnapshot(
        card: String = "CF-12",
        title: String = "[Storefront] Fix checkout totals",
        desc: String = "Old description.",
        list: ListKind = .backlog,
        openAskAt: Date? = nil,
        openAsk: TrelloComment? = nil
    ) -> CardSnapshot {
        CardSnapshot(
            card: card,
            title: title,
            desc: desc,
            list: list,
            openAskAt: openAskAt,
            openAsk: openAsk
        )
    }

    private func makeSession(
        proposals: [ChatProposalItem],
        support: URL? = nil
    ) -> ChatSession {
        ChatSession(
            id: "session-apply-test",
            turns: [
                ChatTurn(
                    question: "Please update these cards.",
                    context: ChatScreenContext(screen: "Board", project: "Storefront"),
                    answer: "Here are the proposed changes.",
                    proposals: proposals
                )
            ],
            support: support
        )
    }

    @Test("S2 text edit apply returns .edit once and a second apply on the same id returns nil")
    func textEditAppliesOnceAndBlocksSecondPress() {
        let snap = makeSnapshot(desc: "Old description.")
        let item = ChatProposalItem(
            checked: CheckedProposal(
                proposal: ChatProposal(
                    id: "p1",
                    kind: .editText,
                    card: "CF-12",
                    before: "Old description.",
                    after: "Updated description.",
                    why: "Clarify scope."
                ),
                snapshot: snap
            ),
            state: .ready
        )
        var session = makeSession(proposals: [item])

        let first = session.apply("p1", current: snap)
        #expect(first == .edit("CF-12", name: nil, desc: "Updated description."))
        #expect(session.proposal(id: "p1")?.state == .applying)

        // Second press writes nothing while applying.
        let second = session.apply("p1", current: snap)
        #expect(second == nil)
        #expect(session.proposal(id: "p1")?.state == .applying)

        // Once finished ok, state becomes applied and another press still writes nothing.
        session.finished("p1", ok: true)
        #expect(session.proposal(id: "p1")?.state == .applied)
        #expect(session.apply("p1", current: snap) == nil)
    }

    @Test("S2 editTitle and comment apply cleanly once")
    func titleEditAndCommentApply() {
        let snap = makeSnapshot()
        let titleItem = ChatProposalItem(
            checked: CheckedProposal(
                proposal: ChatProposal(
                    id: "p-title",
                    kind: .editTitle,
                    card: "CF-12",
                    before: "[Storefront] Fix checkout totals",
                    after: "[Storefront] Round checkout totals",
                    why: "More specific title."
                ),
                snapshot: snap
            )
        )
        let commentItem = ChatProposalItem(
            checked: CheckedProposal(
                proposal: ChatProposal(
                    id: "p-comment",
                    kind: .comment,
                    card: "CF-12",
                    after: "Please keep legacy rounding for existing invoices.",
                    why: "Record constraint."
                ),
                snapshot: snap
            )
        )
        var session = makeSession(proposals: [titleItem, commentItem])

        #expect(session.apply("p-title", current: snap) == .edit("CF-12", name: "[Storefront] Round checkout totals", desc: nil))
        #expect(session.apply("p-title", current: snap) == nil)

        #expect(session.apply("p-comment", current: snap) == .comment("CF-12", "Please keep legacy rounding for existing invoices."))
        #expect(session.apply("p-comment", current: snap) == nil)
    }

    @Test("S2 apply with changed current text returns nil and marks stale with fresh before and same after")
    func changedTextGoesStaleWithFreshBeforeAndSameAfter() throws {
        let saved = makeSnapshot(desc: "Original text.")
        let changed = makeSnapshot(desc: "Someone else edited this text.")
        let item = ChatProposalItem(
            checked: CheckedProposal(
                proposal: ChatProposal(
                    id: "p1",
                    kind: .editText,
                    card: "CF-12",
                    before: "Original text.",
                    after: "Proposed replacement text.",
                    why: "Tighten wording."
                ),
                snapshot: saved
            )
        )
        var session = makeSession(proposals: [item])

        let write = session.apply("p1", current: changed)
        #expect(write == nil)

        let state = try #require(session.proposal(id: "p1")?.state)
        guard case .stale(let reason, fresh: let fresh) = state else {
            Issue.record("Expected .stale state, got \(state)")
            return
        }
        #expect(reason.contains("text changed"))
        let refreshed = try #require(fresh)
        #expect(refreshed.proposal.id == "p1")
        #expect(refreshed.proposal.kind == .editText)
        #expect(refreshed.proposal.card == "CF-12")
        #expect(refreshed.proposal.before == "Someone else edited this text.")
        #expect(refreshed.proposal.after == "Proposed replacement text.")
        #expect(refreshed.snapshot == changed)
        #expect(refreshed.refreshed == true)

        // Pressing apply again on a stale item still returns nil.
        #expect(session.apply("p1", current: changed) == nil)

        // Accepting the fresh snapshot returns it to ready and allows applying against the new card.
        #expect(session.refresh("p1", project: "Storefront", cards: [changed]) == true)
        #expect(session.proposal(id: "p1")?.state == .ready)
        #expect(session.proposal(id: "p1")?.checked == refreshed)
        #expect(session.apply("p1", current: changed) == .edit("CF-12", name: nil, desc: "Proposed replacement text."))
    }

    @Test("Stale editTitle and move refresh before from current title and list; missing card leaves fresh nil")
    func staleTitleMoveAndDeletedCard() throws {
        let saved = makeSnapshot(title: "[Storefront] Old title", list: .backlog)
        let movedAndRenamed = makeSnapshot(title: "[Storefront] Newer title", list: .ready)

        let titleItem = ChatProposalItem(
            checked: CheckedProposal(
                proposal: ChatProposal(
                    id: "p-title",
                    kind: .editTitle,
                    card: "CF-12",
                    before: "[Storefront] Old title",
                    after: "[Storefront] Proposed title",
                    why: "Rename."
                ),
                snapshot: saved
            )
        )
        let moveItem = ChatProposalItem(
            checked: CheckedProposal(
                proposal: ChatProposal(
                    id: "p-move",
                    kind: .move,
                    card: "CF-12",
                    before: ListKind.backlog.rawValue,
                    after: ListKind.discarded.rawValue,
                    list: .discarded,
                    why: "No longer needed."
                ),
                snapshot: saved
            )
        )
        let goneItem = ChatProposalItem(
            checked: CheckedProposal(
                proposal: ChatProposal(
                    id: "p-gone",
                    kind: .editText,
                    card: "CF-12",
                    before: "Old description.",
                    after: "New description.",
                    why: "Update."
                ),
                snapshot: saved
            )
        )
        var session = makeSession(proposals: [titleItem, moveItem, goneItem])

        #expect(session.apply("p-title", current: movedAndRenamed) == nil)
        if case .stale(let reason, fresh: let fresh)? = session.proposal(id: "p-title")?.state {
            #expect(reason.contains("title changed"))
            let refreshed = try #require(fresh)
            #expect(refreshed.proposal.before == "[Storefront] Newer title")
            #expect(refreshed.proposal.after == "[Storefront] Proposed title")
            #expect(refreshed.snapshot == movedAndRenamed)
        } else {
            Issue.record("Expected stale title item")
        }

        #expect(session.apply("p-move", current: movedAndRenamed) == nil)
        if case .stale(let reason, fresh: let fresh)? = session.proposal(id: "p-move")?.state {
            #expect(reason.contains("moved"))
            let refreshed = try #require(fresh)
            #expect(refreshed.proposal.before == ListKind.ready.rawValue)
            #expect(refreshed.proposal.after == ListKind.discarded.rawValue)
            #expect(refreshed.proposal.list == .discarded)
            #expect(refreshed.snapshot == movedAndRenamed)
        } else {
            Issue.record("Expected stale move item")
        }

        // Card gone (current == nil): stale with fresh == nil, and refresh refuses it.
        #expect(session.apply("p-gone", current: nil) == nil)
        if case .stale(let reason, fresh: let fresh)? = session.proposal(id: "p-gone")?.state {
            #expect(reason.contains("no longer on the board"))
            #expect(fresh == nil)
            #expect(session.refresh("p-gone", project: "Storefront", cards: [movedAndRenamed]) == false)
        } else {
            Issue.record("Expected stale item with nil fresh when card is gone")
        }
    }

    @Test("S3 decision with newer ask goes stale with new question as before; no open ask gives nil fresh; unchanged ask returns .answer")
    func decisionAnswerStalenessAndApply() throws {
        let windowTime = sampleTime
        let ask1Time = sampleTime.addingTimeInterval(30)
        let ask2Time = sampleTime.addingTimeInterval(90)

        let trelloCard = TrelloCard(id: "CF-45", shortLink: "CF-45", name: "[Storefront] Tax rounding", desc: standaloneContractDesc, lastActivity: sampleTime)
        let ask1 = TrelloComment(at: ask1Time, text: "Dispatcher | Sergio ask:\nRound tax per line?\nReply with a comment on this card; I pass it on and resume.")
        let ask2 = TrelloComment(at: ask2Time, text: "Dispatcher | Sergio ask:\nRound tax per invoice instead?\nReply with a comment on this card; I pass it on and resume.")

        var dispatcher = DispatcherData()
        dispatcher.cards["CF-45"] = CardState(shortLink: "CF-45", phase: .asking, phaseAt: windowTime, askAt: windowTime, resumeTo: "building")

        let firstBoard = buildSnapshot(
            trello: [TrelloList(name: "Needs you", cards: [trelloCard])],
            dispatcher: dispatcher,
            t3: nil,
            comments: ["CF-45": [ask1]],
            now: ask2Time
        )
        let newerBoard = buildSnapshot(
            trello: [TrelloList(name: "Needs you", cards: [trelloCard])],
            dispatcher: dispatcher,
            t3: nil,
            comments: ["CF-45": [ask1, ask2]],
            now: ask2Time
        )

        let savedSnap = CardSnapshot(card: trelloCard, list: .needsYou, decisions: firstBoard.decisions)
        let newerAskSnap = CardSnapshot(card: trelloCard, list: .needsYou, decisions: newerBoard.decisions)
        let closedAskSnap = CardSnapshot(card: trelloCard, list: .needsYou, decisions: [])

        func makeCheckedAnswer(id: String) throws -> ChatProposalItem {
            let proposal = ChatProposal(
                id: id,
                kind: .answerDecision,
                card: "CF-45",
                before: "Round tax per line?",
                after: "Yes, round per line.",
                why: "Matches billing spec."
            )
            let result = validate(proposal, project: "Storefront", cards: [savedSnap], decisions: firstBoard.decisions)
            guard case .success(let checked) = result else {
                Issue.record("Expected answerDecision validation to succeed")
                throw CancellationError()
            }
            return ChatProposalItem(checked: checked)
        }

        var session = makeSession(proposals: [
            try makeCheckedAnswer(id: "p-newer"),
            try makeCheckedAnswer(id: "p-closed"),
            try makeCheckedAnswer(id: "p-ok"),
        ])

        // Newer ask -> stale with new question as before, same after.
        #expect(session.apply("p-newer", current: newerAskSnap) == nil)
        if case .stale(let reason, fresh: let fresh)? = session.proposal(id: "p-newer")?.state {
            #expect(reason.contains("open question"))
            let refreshed = try #require(fresh)
            #expect(refreshed.proposal.kind == .answerDecision)
            #expect(refreshed.proposal.before == "Round tax per invoice instead?")
            #expect(refreshed.proposal.after == "Yes, round per line.")
            #expect(refreshed.snapshot == newerAskSnap)
        } else {
            Issue.record("Expected stale state for newer ask")
        }

        // No open ask -> stale with fresh == nil.
        #expect(session.apply("p-closed", current: closedAskSnap) == nil)
        if case .stale(let reason, fresh: let fresh)? = session.proposal(id: "p-closed")?.state {
            #expect(reason.contains("cleared"))
            #expect(fresh == nil)
        } else {
            Issue.record("Expected stale state with nil fresh when open ask is cleared")
        }

        // Unchanged ask -> returns .answer once, second press returns nil.
        #expect(session.apply("p-ok", current: savedSnap) == .answer("CF-45", "Yes, round per line."))
        #expect(session.proposal(id: "p-ok")?.state == .applying)
        #expect(session.apply("p-ok", current: savedSnap) == nil)
    }

    @Test("S5 create in To Do and move to Discarded in one turn both apply cleanly")
    func createAndMoveInOneTurn() {
        let moveSnap = makeSnapshot(card: "CF-19", title: "[Storefront] Legacy export", list: .backlog)
        let createItem = ChatProposalItem(
            checked: CheckedProposal(
                proposal: ChatProposal(
                    id: "p1",
                    kind: .create,
                    after: standaloneContractDesc,
                    list: .toDo,
                    title: "[Storefront] New receipt export",
                    why: "Replace legacy export."
                ),
                snapshot: nil
            )
        )
        let moveItem = ChatProposalItem(
            checked: CheckedProposal(
                proposal: ChatProposal(
                    id: "p2",
                    kind: .move,
                    card: "CF-19",
                    before: ListKind.backlog.rawValue,
                    after: ListKind.discarded.rawValue,
                    list: .discarded,
                    why: "Superseded by the new card."
                ),
                snapshot: moveSnap
            )
        )
        var session = makeSession(proposals: [createItem, moveItem])

        let created = session.apply("p1", current: nil)
        #expect(created == .create(.toDo, title: "[Storefront] New receipt export", desc: standaloneContractDesc))
        #expect(session.proposal(id: "p1")?.state == .applying)
        #expect(session.proposal(id: "p2")?.state == .ready)

        let moved = session.apply("p2", current: moveSnap)
        #expect(moved == .move("CF-19", .discarded))
        #expect(session.proposal(id: "p2")?.state == .applying)

        // Second press on either writes nothing.
        #expect(session.apply("p1", current: nil) == nil)
        #expect(session.apply("p2", current: moveSnap) == nil)
    }

    @Test("chatRequest matches CherryWriter for edit, move, comment, create and returns nil for answer or missing list")
    func chatRequestMatchesCherryWriter() {
        let lists: [ListKind: String] = [
            .backlog: "list-backlog",
            .toDo: "list-todo",
            .ready: "list-ready",
            .discarded: "list-discarded",
        ]
        let writer = CherryWriter()

        #expect(
            chatRequest(.edit("CF-7", name: "[Shop] A & B", desc: nil), lists: lists)
                == writer.edit(card: "CF-7", name: "[Shop] A & B", desc: nil)
        )
        #expect(
            chatRequest(.edit("CF-7", name: nil, desc: "Line 1\n& Line 2"), lists: lists)
                == writer.edit(card: "CF-7", name: nil, desc: "Line 1\n& Line 2")
        )
        #expect(
            chatRequest(.move("CF-7", .discarded), lists: lists)
                == writer.move(card: "CF-7", toList: "list-discarded")
        )
        #expect(
            chatRequest(.comment("CF-7", "Keep old rounding."), lists: lists)
                == writer.comment(card: "CF-7", text: "Keep old rounding.")
        )
        #expect(
            chatRequest(.create(.toDo, title: "[Shop] New card", desc: "Body text"), lists: lists)
                == writer.create(list: "list-todo", name: "[Shop] New card", desc: "Body text")
        )
        #expect(chatRequest(.answer("CF-7", "Round per line."), lists: lists) == nil)

        // Missing list id returns nil rather than building a broken request.
        #expect(chatRequest(.move("CF-7", .discarded), lists: [.toDo: "list-todo"]) == nil)
        #expect(chatRequest(.create(.toDo, title: "[Shop] New card", desc: "Body"), lists: [.discarded: "list-discarded"]) == nil)
        // An edit with neither field still matches CherryWriter.
        #expect(
            chatRequest(.edit("CF-7", name: nil, desc: nil), lists: lists)
                == writer.edit(card: "CF-7", name: nil, desc: nil)
        )
    }

    @Test("finished(ok: false) leaves item failed with message, and retry returns it to ready for another apply")
    func finishedFailedAndRetry() {
        let snap = makeSnapshot()
        let item = ChatProposalItem(
            checked: CheckedProposal(
                proposal: ChatProposal(
                    id: "p1",
                    kind: .comment,
                    card: "CF-12",
                    after: "Note on card.",
                    why: "Add note."
                ),
                snapshot: snap
            )
        )
        var session = makeSession(proposals: [item])

        #expect(session.apply("p1", current: snap) == .comment("CF-12", "Note on card."))
        session.finished("p1", ok: false, message: "CherryAgent timed out.")
        #expect(session.proposal(id: "p1")?.state == .failed("CherryAgent timed out."))

        // Not ready while failed.
        #expect(session.apply("p1", current: snap) == nil)

        // Moving failed back to ready lets it be applied again.
        #expect(session.retry("p1") == true)
        #expect(session.proposal(id: "p1")?.state == .ready)

        let retried = session.apply("p1", current: snap)
        #expect(retried == .comment("CF-12", "Note on card."))
        #expect(session.proposal(id: "p1")?.state == .applying)

        session.finished("p1", ok: true)
        #expect(session.proposal(id: "p1")?.state == .applied)
        #expect(session.retry("p1") == false)
    }

    @Test("Non-ready items, unknown ids, wrong-card snapshots, and late finished calls are handled safely")
    func nonReadyUnknownAndWrongCard() {
        let snap = makeSnapshot(card: "CF-12")
        let wrongCard = makeSnapshot(card: "CF-99")
        let refusedItem = ChatProposalItem(
            checked: CheckedProposal(
                proposal: ChatProposal(id: "p-refused", kind: .move, card: "CF-12", list: .done, why: "Done"),
                snapshot: nil
            ),
            state: .refused("Cannot move to Done.")
        )
        let appliedItem = ChatProposalItem(
            checked: CheckedProposal(
                proposal: ChatProposal(id: "p-applied", kind: .comment, card: "CF-12", after: "Hi", why: "Hi"),
                snapshot: snap
            ),
            state: .applied
        )
        let readyItem = ChatProposalItem(
            checked: CheckedProposal(
                proposal: ChatProposal(id: "p-ready", kind: .comment, card: "CF-12", after: "Hi", why: "Hi"),
                snapshot: snap
            ),
            state: .ready
        )
        var session = makeSession(proposals: [refusedItem, appliedItem, readyItem])

        #expect(session.apply("does-not-exist", current: snap) == nil)
        #expect(session.apply("p-refused", current: snap) == nil)
        #expect(session.apply("p-applied", current: snap) == nil)

        // finished() is a no-op when an item is not .applying.
        session.finished("p-ready", ok: true)
        #expect(session.proposal(id: "p-ready")?.state == .ready)
        session.finished("p-applied", ok: false, message: "Late error")
        #expect(session.proposal(id: "p-applied")?.state == .applied)
        session.finished("p-refused", ok: true)
        #expect(session.proposal(id: "p-refused")?.state == .refused("Cannot move to Done."))

        // Snapshot for a different card marks stale with nil fresh (never refreshes from the wrong card).
        #expect(session.apply("p-ready", current: wrongCard) == nil)
        if case .stale(let reason, fresh: let fresh)? = session.proposal(id: "p-ready")?.state {
            #expect(reason.contains("CF-99"))
            #expect(fresh == nil)
        } else {
            Issue.record("Expected stale with nil fresh for wrong-card snapshot")
        }
    }

    @Test("State transitions persist to ChatProposalStore when configured across multiple turns")
    func stateTransitionsPersistToStoreAcrossTurns() throws {
        let support = FileManager.default.temporaryDirectory
            .appendingPathComponent("cherry-chat-apply-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: support) }

        let snap1 = makeSnapshot(card: "CF-12")
        let snap2 = makeSnapshot(card: "CF-13", title: "[Storefront] Fix tax")
        let item1 = ChatProposalItem(
            checked: CheckedProposal(
                proposal: ChatProposal(
                    id: "p1",
                    kind: .editText,
                    card: "CF-12",
                    before: "Old description.",
                    after: "New description.",
                    why: "Clarify."
                ),
                snapshot: snap1
            )
        )
        let item2 = ChatProposalItem(
            checked: CheckedProposal(
                proposal: ChatProposal(
                    id: "p2",
                    kind: .comment,
                    card: "CF-13",
                    after: "Second turn note.",
                    why: "Add note."
                ),
                snapshot: snap2
            )
        )
        var session = ChatSession(
            id: "session-multi-turn",
            turns: [
                ChatTurn(question: "Turn 1", context: ChatScreenContext(screen: "Board", project: "Storefront"), proposals: [item1]),
                ChatTurn(question: "Turn 2", context: ChatScreenContext(screen: "Board", project: "Storefront"), proposals: [item2]),
            ],
            support: support
        )

        _ = session.apply("p2", current: snap2)
        #expect(try session.store?.proposal(id: "p2")?.state == .applying)
        #expect(try session.store?.proposal(id: "p1")?.state == .ready)

        session.finished("p2", ok: false, message: "Offline.")
        #expect(try session.store?.proposal(id: "p2")?.state == .failed("Offline."))

        session.retry("p2")
        #expect(try session.store?.proposal(id: "p2")?.state == .ready)

        _ = session.apply("p2", current: snap2)
        session.finished("p2", ok: true)
        #expect(try session.store?.proposal(id: "p2")?.state == .applied)
    }

    @Test("Refresh re-checks the fresh proposal: a move the board now refuses becomes refused and keeps the refreshed preview")
    func refreshRefusesWhatTheNewBoardRefuses() throws {
        let saved = makeSnapshot(card: "CF-19", list: .backlog)
        let building = makeSnapshot(card: "CF-19", list: .building)
        let item = ChatProposalItem(
            checked: CheckedProposal(
                proposal: ChatProposal(
                    id: "p-move",
                    kind: .move,
                    card: "CF-19",
                    before: ListKind.backlog.rawValue,
                    after: ListKind.discarded.rawValue,
                    list: .discarded,
                    why: "Superseded."
                ),
                snapshot: saved
            )
        )
        var session = makeSession(proposals: [item])

        #expect(session.apply("p-move", current: building) == nil)
        guard case .stale(_, fresh: let fresh)? = session.proposal(id: "p-move")?.state else {
            Issue.record("Expected stale move")
            return
        }
        let refreshed = try #require(fresh)

        #expect(session.refresh("p-move", project: "Storefront", cards: [building]) == false)
        guard case .refused(let reason)? = session.proposal(id: "p-move")?.state else {
            Issue.record("Expected refused after refresh against a card in Building")
            return
        }
        #expect(!reason.isEmpty)
        #expect(session.proposal(id: "p-move")?.checked == refreshed)
        #expect(session.apply("p-move", current: building) == nil)
    }

    @Test("Refresh keeps the item stale when the refreshed proposal cannot be saved")
    func refreshNeedsASuccessfulSave() throws {
        let support = FileManager.default.temporaryDirectory
            .appendingPathComponent("cherry-chat-apply-save-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: support) }

        let saved = makeSnapshot(desc: "Original text.")
        let changed = makeSnapshot(desc: "Someone else edited this text.")
        let item = ChatProposalItem(
            checked: CheckedProposal(
                proposal: ChatProposal(
                    id: "p1",
                    kind: .editText,
                    card: "CF-12",
                    before: "Original text.",
                    after: "Proposed replacement text.",
                    why: "Tighten wording."
                ),
                snapshot: saved
            )
        )
        var session = makeSession(proposals: [item], support: support)
        #expect(session.apply("p1", current: changed) == nil)
        let staleState = try #require(session.proposal(id: "p1")?.state)

        // Put a folder where proposals.json goes, so the save fails.
        let file = try #require(session.store?.fileURL)
        try? FileManager.default.removeItem(at: file)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true)

        #expect(session.refresh("p1", project: "Storefront", cards: [changed]) == false)
        #expect(session.proposal(id: "p1")?.state == staleState)
        #expect(session.problem != nil)
        #expect(session.apply("p1", current: changed) == nil)
    }
}
