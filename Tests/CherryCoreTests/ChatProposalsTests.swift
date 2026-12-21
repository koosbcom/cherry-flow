import Foundation
import Testing
@testable import CherryCore

private let validContractDesc = """
Repo: acme/storefront
Depends on: D1 CF-10 merged

## Acceptance criteria
- tests pass
"""

private let standaloneContractDesc = """
Repo: acme/storefront
Depends on: none

## Acceptance criteria
- tests pass
"""

private let sampleTime = Date(timeIntervalSince1970: 1_796_731_200) // 2026-12-08 12:00:00 UTC

private func makeTask(
    id: String,
    project: String = "Storefront",
    title: String = "A task",
    list: ListKind = .needsYou
) -> TaskItem {
    TaskItem(
        id: id,
        shortLink: id,
        url: URL(string: "cherryflow://card/\(id)")!,
        project: project,
        title: title,
        topic: nil,
        list: list,
        phase: nil,
        status: "Needs your answer",
        running: false,
        stuck: nil,
        since: sampleTime,
        lastActivity: nil,
        repo: nil,
        pr: nil
    )
}

private func makeDecision(
    cardID: String,
    project: String = "Storefront",
    question: String = "Round per line or per invoice?",
    askAt: Date = sampleTime,
    resumeTo: String? = "building",
    answer: Answerable? = nil
) -> Decision {
    var d = Decision(kind: .question, question: question, reason: "Two options.", askedAt: askAt)
    d.card = makeTask(id: cardID, project: project, title: "Rounding")
    d.ask = TrelloComment(at: askAt, text: question)
    d.answer = answer ?? .yes(AnswerWindow(askAt: askAt, phaseAt: askAt, resumeTo: resumeTo))
    return d
}

@Suite struct ChatProposalsTests {

    // MARK: - Codable & Models

    @Test("ChatProposal and CardSnapshot round-trip through Codable") func codableRoundTrip() throws {
        #expect(ChatChangeKind.allCases.count == 6)

        let proposal = ChatProposal(
            id: "p1",
            kind: .move,
            card: "CF-10",
            before: "To Do",
            after: "Discarded",
            list: .discarded,
            title: nil,
            why: "Replaced by a cleaner card."
        )
        let encodedProposal = try JSONEncoder().encode(proposal)
        let decodedProposal = try JSONDecoder().decode(ChatProposal.self, from: encodedProposal)
        #expect(decodedProposal == proposal)

        let openDecision = makeDecision(cardID: "CF-10", askAt: sampleTime)
        let snapshot = CardSnapshot(
            card: "CF-10",
            title: "[Storefront] Add receipt export",
            desc: standaloneContractDesc,
            list: .needsYou,
            openAskAt: sampleTime,
            openAsk: openDecision.ask
        )
        let encodedSnapshot = try JSONEncoder().encode(snapshot)
        let decodedSnapshot = try JSONDecoder().decode(CardSnapshot.self, from: encodedSnapshot)
        #expect(decodedSnapshot == snapshot)

        // Convenience init captures AnswerWindow.askAt and Decision.ask from the board's open decision.
        let trelloCard = TrelloCard(id: "CF-10", shortLink: "CF-10", name: "[Storefront] Add receipt export", desc: standaloneContractDesc, lastActivity: sampleTime)
        let fromCard = CardSnapshot(card: trelloCard, list: .needsYou, decisions: [openDecision])
        #expect(fromCard == snapshot)
    }

    // MARK: - Parsing replies

    @Test("S5 parseChatReply reads answer and two proposals between markers") func parseAnswerAndProposals() {
        let raw = """
        I looked at the board and prepared both changes.
        === CHAT REPLY ===
        ```json
        {
          "answer": "I proposed creating the new card in To Do and moving CF-10 to Discarded.",
          "proposals": [
            {
              "id": "p1",
              "kind": "create",
              "list": "To Do",
              "title": "[Storefront] Export receipts",
              "after": "Repo: acme/storefront\\nDepends on: none\\n\\n## Acceptance criteria\\n- tests pass",
              "why": "Track the replacement work."
            },
            {
              "id": "p2",
              "kind": "move",
              "card": "CF-10",
              "before": "To Do",
              "list": "Discarded",
              "why": "Superseded by the new card."
            }
          ]
        }
        ```
        === END ===
        """
        let reply = parseChatReply(raw)
        #expect(reply.problems.isEmpty)
        #expect(reply.answer == "I proposed creating the new card in To Do and moving CF-10 to Discarded.")
        #expect(reply.blocks == nil)
        #expect(reply.proposals.count == 2)
        #expect(reply.proposals[0].kind == .create)
        #expect(reply.proposals[0].list == .toDo)
        #expect(reply.proposals[0].title == "[Storefront] Export receipts")
        #expect(reply.proposals[1].kind == .move)
        #expect(reply.proposals[1].card == "CF-10")
        #expect(reply.proposals[1].list == .discarded)

        let existing = CardSnapshot(
            card: "CF-10",
            title: "[Storefront] Old export",
            desc: standaloneContractDesc,
            list: .toDo
        )
        let results = reply.proposals.map { validate($0, project: "Storefront", cards: [existing], decisions: []) }
        let checked = results.compactMap { try? $0.get() }
        #expect(checked.count == 2)
        #expect(checked[0].proposal.kind == .create)
        #expect(checked[0].proposal.list == .toDo)
        #expect(checked[0].snapshot == nil)
        #expect(checked[1].proposal.kind == .move)
        #expect(checked[1].proposal.list == .discarded)
        #expect(checked[1].snapshot == existing)
    }

    @Test("parseChatReply reads explain blocks, CRLF, and takes the last marker block") func parseBlocksAndEdgeFormatting() {
        let raw = "=== CHAT REPLY ===\r\n{\"answer\": \"Old draft\"}\r\n=== END ===\r\n" +
            "=== CHAT REPLY ===\r\n" +
            "{\r\n" +
            "  \"blocks\": [\r\n" +
            "    {\"type\": \"verdict\", \"tone\": \"warn\", \"text\": \"CF-10 is waiting on an answer.\"}\r\n" +
            "  ],\r\n" +
            "  \"proposals\": [\r\n" +
            "    {\"kind\": \"move\", \"card\": \"CF-10\", \"before\": \"To Do\", \"after\": \"Discarded\", \"why\": \"Drop it.\"}\r\n" +
            "  ]\r\n" +
            "}\r\n" +
            "=== END ==="
        let reply = parseChatReply(raw)
        #expect(reply.problems.isEmpty)
        #expect(reply.answer == nil)
        #expect(reply.blocks == [.verdict(.warn, "CF-10 is waiting on an answer.")])
        #expect(reply.proposals.count == 1)
        #expect(reply.proposals[0].id == "p1")
        #expect(reply.proposals[0].list == .discarded)
    }

    @Test("parseChatReply reports shape problems for missing markers, bad JSON, bad blocks and bad proposals") func parseShapeProblems() {
        let noMarkers = parseChatReply("Just plain prose with no markers.")
        #expect(!noMarkers.problems.isEmpty)
        #expect(noMarkers.proposals.isEmpty)

        let unclosed = parseChatReply("=== CHAT REPLY ===\n{\"answer\": \"Hi\"}")
        #expect(!unclosed.problems.isEmpty)

        let badJSON = parseChatReply("=== CHAT REPLY ===\n{not json}\n=== END ===")
        #expect(!badJSON.problems.isEmpty)

        let missingAnswer = parseChatReply("=== CHAT REPLY ===\n{\"proposals\": []}\n=== END ===")
        #expect(!missingAnswer.problems.isEmpty)

        let badProposal = parseChatReply("""
        === CHAT REPLY ===
        {
          "answer": "Here you go.",
          "proposals": [
            {"id": "p1", "kind": "deleteCard", "card": "CF-10"},
            {"id": "p2", "kind": "move", "card": "CF-10", "list": "Nonexistent"},
            {"id": "p3", "kind": "comment", "card": "CF-10", "after": "Valid comment."},
            {"id": "p3", "kind": "comment", "card": "CF-10", "after": "Duplicate id."}
          ]
        }
        === END ===
        """)
        #expect(badProposal.problems.count >= 3)
        #expect(badProposal.proposals.count == 1)
        #expect(badProposal.proposals[0].id == "p3")
    }

    // MARK: - Validate: each of the six kinds (passing + refusals)

    @Test("editTitle passes with kept prefix on one line and refuses bad titles") func validateEditTitle() {
        let card = CardSnapshot(card: "CF-10", title: "[Storefront] Old title", desc: standaloneContractDesc, list: .toDo)

        let ok = ChatProposal(id: "p1", kind: .editTitle, card: "CF-10", before: "[Storefront] Old title", after: "[Storefront] Clearer title", why: "Clarify scope.")
        let okResult = validate(ok, project: "Storefront", cards: [card], decisions: [])
        guard case .success(let checked) = okResult else {
            Issue.record("Expected editTitle to pass: \(okResult)")
            return
        }
        #expect(checked.proposal.after == "[Storefront] Clearer title")
        #expect(checked.snapshot == card)
        #expect(checked.refreshed == false)

        let multiline = ChatProposal(id: "p2", kind: .editTitle, card: "CF-10", before: card.title, after: "[Storefront] Line one\nLine two", why: "Bad")
        #expect((try? validate(multiline, project: "Storefront", cards: [card], decisions: []).get()) == nil)

        let droppedPrefix = ChatProposal(id: "p3", kind: .editTitle, card: "CF-10", before: card.title, after: "Clearer title", why: "Bad")
        #expect((try? validate(droppedPrefix, project: "Storefront", cards: [card], decisions: []).get()) == nil)

        let wrongPrefix = ChatProposal(id: "p4", kind: .editTitle, card: "CF-10", before: card.title, after: "[Billing] Clearer title", why: "Bad")
        #expect((try? validate(wrongPrefix, project: "Storefront", cards: [card], decisions: []).get()) == nil)

        let emptyAfterPrefix = ChatProposal(id: "p5", kind: .editTitle, card: "CF-10", before: card.title, after: "[Storefront]   ", why: "Bad")
        #expect((try? validate(emptyAfterPrefix, project: "Storefront", cards: [card], decisions: []).get()) == nil)
    }

    @Test("editText enforces 16,384 limit and To Do / Ready contract") func validateEditText() {
        let toDoCard = CardSnapshot(card: "CF-10", title: "[Storefront] Task", desc: standaloneContractDesc, list: .toDo)
        let readyCard = CardSnapshot(card: "CF-11", title: "[Storefront] Ready task", desc: standaloneContractDesc, list: .ready)
        let backlogCard = CardSnapshot(card: "CF-12", title: "[Storefront] Backlog idea", desc: "Rough notes", list: .backlog)
        let cards = [toDoCard, readyCard, backlogCard]

        // Passing edit on To Do
        let okToDo = ChatProposal(id: "p1", kind: .editText, card: "CF-10", before: standaloneContractDesc, after: validContractDesc, why: "Add dependency.")
        guard case .success(let checked) = validate(okToDo, project: "Storefront", cards: cards, decisions: []) else {
            Issue.record("Expected To Do editText to pass")
            return
        }
        #expect(checked.refreshed == false)
        #expect(checked.snapshot == toDoCard)

        // Refused edit on To Do missing Repo:
        let badToDo = ChatProposal(id: "p2", kind: .editText, card: "CF-10", before: standaloneContractDesc, after: "Depends on: none\n\n## Acceptance criteria\n- tests pass", why: "Trim")
        guard case .failure(let toDoRefusal) = validate(badToDo, project: "Storefront", cards: cards, decisions: []) else {
            Issue.record("Expected To Do editText without Repo: to be refused")
            return
        }
        #expect(toDoRefusal.reason.contains("Repo:"))

        // Refused edit on Ready missing ## Acceptance criteria
        let badReady = ChatProposal(id: "p3", kind: .editText, card: "CF-11", before: standaloneContractDesc, after: "Repo: acme/storefront\nDepends on: none", why: "Trim")
        #expect((try? validate(badReady, project: "Storefront", cards: cards, decisions: []).get()) == nil)

        // Passing long edit (10,000 chars) on Backlog, refused over 16,384 chars
        let medium = String(repeating: "a", count: 10_000)
        let okBacklog = ChatProposal(id: "p4", kind: .editText, card: "CF-12", before: "Rough notes", after: medium, why: "Expand notes.")
        #expect((try? validate(okBacklog, project: "Storefront", cards: cards, decisions: []).get()) != nil)

        let tooLong = String(repeating: "a", count: 16_385)
        let badBacklog = ChatProposal(id: "p5", kind: .editText, card: "CF-12", before: "Rough notes", after: tooLong, why: "Too big")
        #expect((try? validate(badBacklog, project: "Storefront", cards: cards, decisions: []).get()) == nil)
    }

    @Test("comment passes when non-empty up to 16,384 chars and refuses empty or oversized") func validateComment() {
        let card = CardSnapshot(card: "CF-10", title: "[Storefront] Task", desc: standaloneContractDesc, list: .building)

        let ok = ChatProposal(id: "p1", kind: .comment, card: "CF-10", after: "Please check the edge case on empty carts.", why: "Leave context.")
        guard case .success(let checked) = validate(ok, project: "Storefront", cards: [card], decisions: []) else {
            Issue.record("Expected comment to pass")
            return
        }
        #expect(checked.snapshot == card)

        let atLimit = ChatProposal(id: "p2", kind: .comment, card: "CF-10", after: String(repeating: "c", count: 16_384), why: "At limit")
        #expect((try? validate(atLimit, project: "Storefront", cards: [card], decisions: []).get()) != nil)

        let empty = ChatProposal(id: "p3", kind: .comment, card: "CF-10", after: "   \n  ", why: "Empty")
        #expect((try? validate(empty, project: "Storefront", cards: [card], decisions: []).get()) == nil)

        let tooLong = ChatProposal(id: "p4", kind: .comment, card: "CF-10", after: String(repeating: "c", count: 16_385), why: "Over limit")
        #expect((try? validate(tooLong, project: "Storefront", cards: [card], decisions: []).get()) == nil)
    }

    @Test("move allows Backlog/To Do/Ready/Discarded, checks To Do contract, and refuses Building/Verifying/Needs you/Done") func validateMove() {
        let backlogGood = CardSnapshot(card: "CF-10", title: "[Storefront] Ready idea", desc: standaloneContractDesc, list: .backlog)
        let backlogDraft = CardSnapshot(card: "CF-11", title: "[Storefront] Rough idea", desc: "Just a note", list: .backlog)
        let backlogBadDep = CardSnapshot(card: "CF-16", title: "[Storefront] Bad dep", desc: "Repo: acme/storefront\nDepends on: D1 CF-999 merged\n\n## Acceptance criteria\n- tests pass", list: .backlog)
        let building = CardSnapshot(card: "CF-12", title: "[Storefront] In flight", desc: standaloneContractDesc, list: .building)
        let verifying = CardSnapshot(card: "CF-13", title: "[Storefront] Reviewing", desc: standaloneContractDesc, list: .verifying)
        let needsYou = CardSnapshot(card: "CF-14", title: "[Storefront] Waiting", desc: standaloneContractDesc, list: .needsYou)
        let done = CardSnapshot(card: "CF-15", title: "[Storefront] Shipped", desc: standaloneContractDesc, list: .done)
        let cards = [backlogGood, backlogDraft, backlogBadDep, building, verifying, needsYou, done]

        // Passing move: Backlog -> To Do (meets contract)
        let toToDo = ChatProposal(id: "p1", kind: .move, card: "CF-10", before: "Backlog", list: .toDo, why: "Ready for dispatcher.")
        #expect((try? validate(toToDo, project: "Storefront", cards: cards, decisions: []).get()) != nil)

        // Passing move: Backlog -> Discarded (no To Do contract required)
        let toDiscarded = ChatProposal(id: "p2", kind: .move, card: "CF-11", before: "Backlog", list: .discarded, why: "No longer needed.")
        #expect((try? validate(toDiscarded, project: "Storefront", cards: cards, decisions: []).get()) != nil)

        // Refused move: Backlog -> To Do when card fails toDoProblems
        let draftToToDo = ChatProposal(id: "p3", kind: .move, card: "CF-11", before: "Backlog", list: .toDo, why: "Promote draft")
        guard case .failure(let contractRefusal) = validate(draftToToDo, project: "Storefront", cards: cards, decisions: []) else {
            Issue.record("Expected move to To Do without contract to be refused")
            return
        }
        #expect(contractRefusal.reason.contains("Repo:"))

        // Refused move: Backlog -> To Do with unknown Depends on card
        let badDepMove = ChatProposal(id: "p3b", kind: .move, card: "CF-16", before: "Backlog", list: .toDo, why: "Promote bad dep")
        #expect((try? validate(badDepMove, project: "Storefront", cards: cards, decisions: []).get()) == nil)

        // Refused moves INTO Building, Verifying, Needs you, Done
        for forbiddenTarget in [ListKind.building, .verifying, .needsYou, .done] {
            let p = ChatProposal(id: "into-\(forbiddenTarget.rawValue)", kind: .move, card: "CF-10", before: "Backlog", list: forbiddenTarget, why: "Forbidden")
            #expect((try? validate(p, project: "Storefront", cards: cards, decisions: []).get()) == nil)
        }

        // Refused moves FROM Building, Verifying, Needs you, Done
        for card in [building, verifying, needsYou, done] {
            let p = ChatProposal(id: "from-\(card.card)", kind: .move, card: card.card, before: card.list.rawValue, list: .discarded, why: "Forbidden")
            #expect((try? validate(p, project: "Storefront", cards: cards, decisions: []).get()) == nil)
        }

        // Refused move to the same list
        let sameList = ChatProposal(id: "same", kind: .move, card: "CF-10", before: "Backlog", list: .backlog, why: "No-op")
        #expect((try? validate(sameList, project: "Storefront", cards: cards, decisions: []).get()) == nil)
    }

    @Test("create allows To Do (with contract) and Backlog, refuses Ready and bad titles") func validateCreate() {
        let existing = CardSnapshot(card: "CF-10", title: "[Storefront] Base card", desc: standaloneContractDesc, list: .toDo)

        let okToDo = ChatProposal(id: "p1", kind: .create, after: validContractDesc, list: .toDo, title: "[Storefront] Follow-up", why: "Next step.")
        guard case .success(let checkedToDo) = validate(okToDo, project: "Storefront", cards: [existing], decisions: []) else {
            Issue.record("Expected create in To Do to pass")
            return
        }
        #expect(checkedToDo.snapshot == nil)
        #expect(staleness(checkedToDo, current: nil) == nil)

        let okBacklog = ChatProposal(id: "p2", kind: .create, after: "Repo: acme/storefront\nDepends on: none\n\nRough idea.", list: .backlog, title: "[Storefront] Later idea", why: "Park for later.")
        #expect((try? validate(okBacklog, project: "Storefront", cards: [existing], decisions: []).get()) != nil)

        // Refused: create in Ready (and other non-To-Do/Backlog lists)
        for forbiddenList in [ListKind.ready, .building, .verifying, .needsYou, .done, .discarded] {
            let p = ChatProposal(id: "in-\(forbiddenList.rawValue)", kind: .create, after: standaloneContractDesc, list: forbiddenList, title: "[Storefront] Skip queue", why: "Bad")
            #expect((try? validate(p, project: "Storefront", cards: [existing], decisions: []).get()) == nil)
        }

        // Refused: missing [Project] prefix, wrong project prefix, or multi-line title
        let noPrefix = ChatProposal(id: "p4", kind: .create, after: "Idea", list: .backlog, title: "Later idea", why: "Bad")
        #expect((try? validate(noPrefix, project: "Storefront", cards: [existing], decisions: []).get()) == nil)

        let wrongProject = ChatProposal(id: "p5", kind: .create, after: "Idea", list: .backlog, title: "[Billing] Later idea", why: "Bad")
        #expect((try? validate(wrongProject, project: "Storefront", cards: [existing], decisions: []).get()) == nil)

        let multilineTitle = ChatProposal(id: "p5b", kind: .create, after: "Idea", list: .backlog, title: "[Storefront] Line 1\nLine 2", why: "Bad")
        #expect((try? validate(multilineTitle, project: "Storefront", cards: [existing], decisions: []).get()) == nil)

        // Refused: create in To Do missing Repo: or naming unknown dependency
        let noRepo = ChatProposal(id: "p6", kind: .create, after: "Depends on: none\n\n## Acceptance criteria\n- tests pass", list: .toDo, title: "[Storefront] Incomplete", why: "Bad")
        guard case .failure(let refusal) = validate(noRepo, project: "Storefront", cards: [existing], decisions: []) else {
            Issue.record("Expected create in To Do without Repo: to be refused")
            return
        }
        #expect(refusal.reason.contains("Repo:"))

        let unknownDep = ChatProposal(id: "p7", kind: .create, after: "Repo: acme/storefront\nDepends on: D1 CF-999 merged\n\n## Acceptance criteria\n- tests pass", list: .toDo, title: "[Storefront] Bad dep", why: "Bad")
        #expect((try? validate(unknownDep, project: "Storefront", cards: [existing], decisions: []).get()) == nil)
    }

    @Test("S3 answerDecision checks .yes, answerProblem and records question in before") func validateAnswerDecision() {
        let card = CardSnapshot(card: "CF-20", title: "[Storefront] Rounding", desc: standaloneContractDesc, list: .needsYou, openAskAt: sampleTime)
        let openDecision = makeDecision(cardID: "CF-20", question: "Round per line or per invoice?", askAt: sampleTime)

        let ok = ChatProposal(id: "p1", kind: .answerDecision, card: "CF-20", before: "Round per line or per invoice?", after: "Round per line.", why: "Matches tax receipts.")
        guard case .success(let checked) = validate(ok, project: "Storefront", cards: [card], decisions: [openDecision]) else {
            Issue.record("Expected answerDecision to pass")
            return
        }
        #expect(checked.proposal.before == "Round per line or per invoice?")
        #expect(checked.snapshot?.openAskAt == sampleTime)
        #expect(checked.refreshed == false)

        // Refused: decision.answer is .no
        let unanswerable = makeDecision(cardID: "CF-20", answer: .no("You already answered this."))
        guard case .failure(let noRefusal) = validate(ok, project: "Storefront", cards: [card], decisions: [unanswerable]) else {
            Issue.record("Expected .no decision to be refused")
            return
        }
        #expect(noRefusal.reason.contains("already answered"))

        // Refused: answerProblem catches signed text, override:, and non-retry on starting window
        let signed = ChatProposal(id: "p2", kind: .answerDecision, card: "CF-20", before: openDecision.question, after: "Helper | Round per line.", why: "Bad")
        #expect((try? validate(signed, project: "Storefront", cards: [card], decisions: [openDecision]).get()) == nil)

        let withOverride = ChatProposal(id: "p3", kind: .answerDecision, card: "CF-20", before: openDecision.question, after: "override: Round per line.", why: "Bad")
        #expect((try? validate(withOverride, project: "Storefront", cards: [card], decisions: [openDecision]).get()) == nil)

        let startingDecision = makeDecision(cardID: "CF-20", question: "Could not start. Retry?", resumeTo: "starting")
        let nonRetry = ChatProposal(id: "p4", kind: .answerDecision, card: "CF-20", before: startingDecision.question, after: "Go ahead.", why: "Bad")
        #expect((try? validate(nonRetry, project: "Storefront", cards: [card], decisions: [startingDecision]).get()) == nil)
        let retry = ChatProposal(id: "p5", kind: .answerDecision, card: "CF-20", before: startingDecision.question, after: "retry", why: "Try again.")
        #expect((try? validate(retry, project: "Storefront", cards: [card], decisions: [startingDecision]).get()) != nil)

        // Refused: no matching open decision
        #expect((try? validate(ok, project: "Storefront", cards: [card], decisions: []).get()) == nil)
    }

    @Test("Another project's card is refused across card-targeting kinds") func refusesOtherProjectCard() {
        let other = CardSnapshot(card: "CF-99", title: "[Billing] Other project card", desc: standaloneContractDesc, list: .toDo)
        let otherDecision = makeDecision(cardID: "CF-99", project: "Billing")

        let proposals = [
            ChatProposal(id: "p1", kind: .editTitle, card: "CF-99", after: "[Billing] Renamed", why: "Test"),
            ChatProposal(id: "p2", kind: .editText, card: "CF-99", after: standaloneContractDesc, why: "Test"),
            ChatProposal(id: "p3", kind: .comment, card: "CF-99", after: "Hello", why: "Test"),
            ChatProposal(id: "p4", kind: .move, card: "CF-99", list: .discarded, why: "Test"),
            ChatProposal(id: "p5", kind: .answerDecision, card: "CF-99", after: "Yes", why: "Test"),
        ]
        for p in proposals {
            #expect((try? validate(p, project: "Storefront", cards: [other], decisions: [otherDecision]).get()) == nil)
        }
    }

    @Test("Differing before is replaced by current value and marked refreshed") func refreshesStaleBefore() {
        let card = CardSnapshot(card: "CF-10", title: "[Storefront] Current title", desc: "Current text", list: .backlog, openAskAt: sampleTime)
        let decision = makeDecision(cardID: "CF-10", question: "Current question?", askAt: sampleTime)

        let editText = ChatProposal(id: "p1", kind: .editText, card: "CF-10", before: "Outdated text", after: "New text", why: "Update.")
        guard case .success(let checkedText) = validate(editText, project: "Storefront", cards: [card], decisions: []) else {
            Issue.record("Expected editText with outdated before to pass as refreshed")
            return
        }
        #expect(checkedText.refreshed == true)
        #expect(checkedText.proposal.before == "Current text")

        let editTitle = ChatProposal(id: "p2", kind: .editTitle, card: "CF-10", before: "[Storefront] Old title", after: "[Storefront] New title", why: "Rename.")
        guard case .success(let checkedTitle) = validate(editTitle, project: "Storefront", cards: [card], decisions: []) else {
            Issue.record("Expected editTitle with outdated before to pass as refreshed")
            return
        }
        #expect(checkedTitle.refreshed == true)
        #expect(checkedTitle.proposal.before == "[Storefront] Current title")

        let move = ChatProposal(id: "p3", kind: .move, card: "CF-10", before: "To Do", list: .discarded, why: "Drop.")
        guard case .success(let checkedMove) = validate(move, project: "Storefront", cards: [card], decisions: []) else {
            Issue.record("Expected move with outdated before to pass as refreshed")
            return
        }
        #expect(checkedMove.refreshed == true)
        #expect(checkedMove.proposal.before == "Backlog")

        let answer = ChatProposal(id: "p4", kind: .answerDecision, card: "CF-10", before: "Old question?", after: "Go ahead.", why: "Answer.")
        guard case .success(let checkedAnswer) = validate(answer, project: "Storefront", cards: [card], decisions: [decision]) else {
            Issue.record("Expected answerDecision with outdated before to pass as refreshed")
            return
        }
        #expect(checkedAnswer.refreshed == true)
        #expect(checkedAnswer.proposal.before == "Current question?")
    }

    // MARK: - Staleness

    @Test("S2 S3 staleness reports title, text, list, open ask and removal changes, nil when unchanged") func stalenessChecks() {
        let saved = CardSnapshot(
            card: "CF-10",
            title: "[Storefront] Task",
            desc: "Original text",
            list: .toDo,
            openAskAt: sampleTime
        )

        #expect(staleness(saved, current: saved) == nil)

        var changedTitle = saved
        changedTitle.title = "[Storefront] Renamed task"
        #expect(staleness(saved, current: changedTitle) != nil)

        var changedText = saved
        changedText.desc = "Edited text"
        #expect(staleness(saved, current: changedText) != nil)

        var changedList = saved
        changedList.list = .ready
        #expect(staleness(saved, current: changedList) != nil)

        var changedAsk = saved
        changedAsk.openAskAt = sampleTime.addingTimeInterval(120)
        #expect(staleness(saved, current: changedAsk) != nil)

        var clearedAsk = saved
        clearedAsk.openAskAt = nil
        #expect(staleness(saved, current: clearedAsk) != nil)

        #expect(staleness(saved, current: nil) != nil)

        let checked = CheckedProposal(
            proposal: ChatProposal(id: "p1", kind: .editText, card: "CF-10", before: "Original text", after: "New text", why: "Edit"),
            snapshot: saved,
            refreshed: false
        )
        #expect(staleness(checked, current: saved) == nil)
        #expect(staleness(checked, current: changedText) != nil)
    }

    // MARK: - Fix request

    @Test("S5 chatFixRequest names both a shape problem and a refused proposal's reason") func fixRequestCombinesProblemsAndRefusals() {
        let existing = CardSnapshot(card: "CF-10", title: "[Storefront] Base", desc: standaloneContractDesc, list: .toDo)
        let badCreate = ChatProposal(
            id: "p1",
            kind: .create,
            after: "Depends on: none\n\n## Acceptance criteria\n- tests pass",
            list: .toDo,
            title: "[Storefront] Missing repo",
            why: "Track follow-up."
        )
        guard case .failure(let refusal) = validate(badCreate, project: "Storefront", cards: [existing], decisions: []) else {
            Issue.record("Expected create without Repo: to be refused")
            return
        }

        let fix = chatFixRequest(
            problems: ["\"blocks\" must be a list of block objects"],
            refusals: [refusal]
        )
        #expect(fix.hasPrefix(fixMarker))
        #expect(fix.contains("\"blocks\" must be a list of block objects"))
        #expect(fix.contains("p1"))
        #expect(fix.contains("Repo:"))
        #expect(fix.contains("=== CHAT REPLY ==="))
        #expect(fix.contains("=== END ==="))

        let onlyProblems = chatFixRequest(problems: ["there is no `=== CHAT REPLY ===` line"], refusals: [])
        #expect(onlyProblems.contains("there is no `=== CHAT REPLY ===` line"))
        #expect(!onlyProblems.contains("Refused proposals:"))

        let onlyRefusals = chatFixRequest(problems: [], refusals: [refusal])
        #expect(onlyRefusals.contains("Repo:"))
        #expect(!onlyRefusals.contains("Shape problems:"))
    }

    // MARK: - Verifier regression tests (F1-F5)

    @Test("F1 editTitle keeps prefix even when existing title has leading whitespace") func editTitleLeadingSpacePrefix() {
        let spaced = CardSnapshot(card: "CF-30", title: " [Storefront] Old title", desc: standaloneContractDesc, list: .backlog)
        let hijack = ChatProposal(id: "f1a", kind: .editTitle, card: "CF-30", after: "[Billing] Hijacked", why: "Bad")
        #expect((try? validate(hijack, project: "Storefront", cards: [spaced], decisions: []).get()) == nil)

        let dropped = ChatProposal(id: "f1b", kind: .editTitle, card: "CF-30", after: "New title", why: "Bad")
        #expect((try? validate(dropped, project: "Storefront", cards: [spaced], decisions: []).get()) == nil)

        let valid = ChatProposal(id: "f1c", kind: .editTitle, card: "CF-30", after: "[Storefront] Clean title", why: "Rename")
        guard case .success(let checked) = validate(valid, project: "Storefront", cards: [spaced], decisions: []) else {
            Issue.record("Expected editTitle keeping [Storefront] to pass")
            return
        }
        #expect(checked.proposal.after == "[Storefront] Clean title")

        let otherCard = CardSnapshot(card: "CF-31", title: "Plain title", desc: "", list: .backlog)
        let hijackOther = ChatProposal(id: "f1d", kind: .editTitle, card: "CF-31", after: "[Billing] Hijacked", why: "Bad")
        #expect((try? validate(hijackOther, project: "Other", cards: [otherCard], decisions: []).get()) == nil)
    }

    @Test("F2 snapshots derive openAskAt from AnswerWindow.askAt on the board's Decision") func snapshotOpenAskFromDecisionWindow() {
        let windowTime1 = sampleTime
        let commentTime = sampleTime.addingTimeInterval(120)
        let answerTime = sampleTime.addingTimeInterval(60) // after windowTime1, before visible commentTime
        let windowTime2 = sampleTime.addingTimeInterval(300)

        let trelloCard = TrelloCard(id: "CF-40", shortLink: "CF-40", name: "[Storefront] Decide", desc: standaloneContractDesc, lastActivity: sampleTime)
        let askComment = TrelloComment(at: commentTime, text: "Dispatcher | Sergio ask:\nRound per line?\nReply with a comment on this card; I pass it on and resume.")
        let userAnswer = TrelloComment(at: answerTime, text: "Round per line.")

        var dispatcher = DispatcherData()
        dispatcher.cards["CF-40"] = CardState(shortLink: "CF-40", phase: .asking, phaseAt: windowTime1, askAt: windowTime1, resumeTo: "building")

        // Before user answers: board decision is open with AnswerWindow.askAt == windowTime1
        let openBoard = buildSnapshot(
            trello: [TrelloList(name: "Needs you", cards: [trelloCard])],
            dispatcher: dispatcher,
            t3: nil,
            comments: ["CF-40": [askComment]],
            now: windowTime2
        )
        let savedSnap = CardSnapshot(card: trelloCard, list: .needsYou, decisions: openBoard.decisions)
        #expect(savedSnap.openAskAt == windowTime1)

        // After user answers (even before commentTime): board marks decision answered, so snapshot clears openAskAt and staleness fires
        let answeredBoard = buildSnapshot(
            trello: [TrelloList(name: "Needs you", cards: [trelloCard])],
            dispatcher: dispatcher,
            t3: nil,
            comments: ["CF-40": [askComment, userAnswer]],
            now: windowTime2
        )
        let answeredSnap = CardSnapshot(card: trelloCard, list: .needsYou, decisions: answeredBoard.decisions)
        #expect(answeredSnap.openAskAt == nil)
        #expect(staleness(savedSnap, current: answeredSnap) != nil)

        // Dispatcher advances AnswerWindow.askAt while ask comment stays the same: staleness still fires
        var newerDispatcher = DispatcherData()
        newerDispatcher.cards["CF-40"] = CardState(shortLink: "CF-40", phase: .asking, phaseAt: windowTime2, askAt: windowTime2, resumeTo: "building")
        let newerWindowBoard = buildSnapshot(
            trello: [TrelloList(name: "Needs you", cards: [trelloCard])],
            dispatcher: newerDispatcher,
            t3: nil,
            comments: ["CF-40": [askComment]],
            now: windowTime2
        )
        let newerWindowSnap = CardSnapshot(card: trelloCard, list: .needsYou, decisions: newerWindowBoard.decisions)
        #expect(newerWindowSnap.openAskAt == windowTime2)
        #expect(staleness(savedSnap, current: newerWindowSnap) != nil)

        // validate always derives snapshot.openAskAt from decisions (window.askAt when open, nil when closed or absent)
        let answerProposal = ChatProposal(id: "f2a", kind: .answerDecision, card: "CF-40", before: "Round per line?", after: "Round per line.", why: "Answer.")
        guard case .success(let checkedOpen) = validate(answerProposal, project: "Storefront", cards: [CardSnapshot(card: "CF-40", title: trelloCard.name, desc: trelloCard.desc, list: .needsYou, openAskAt: commentTime)], decisions: openBoard.decisions) else {
            Issue.record("Expected answerDecision to pass")
            return
        }
        #expect(checkedOpen.snapshot?.openAskAt == windowTime1)
        #expect(staleness(checkedOpen, current: savedSnap) == nil)
        #expect(staleness(checkedOpen, current: answeredSnap) != nil)
        #expect(staleness(checkedOpen, current: newerWindowSnap) != nil)

        let commentProposal = ChatProposal(id: "f2b", kind: .comment, card: "CF-40", after: "Follow-up note.", why: "Note")
        guard case .success(let checkedAnswered) = validate(commentProposal, project: "Storefront", cards: [savedSnap], decisions: answeredBoard.decisions) else {
            Issue.record("Expected comment to pass")
            return
        }
        #expect(checkedAnswered.snapshot?.openAskAt == nil)

        guard case .success(let checkedNoDecision) = validate(commentProposal, project: "Storefront", cards: [savedSnap], decisions: []) else {
            Issue.record("Expected comment without open decision to pass")
            return
        }
        #expect(checkedNoDecision.snapshot?.openAskAt == nil)
    }

    @Test("F3 To Do contract resolves imported card short links") func toDoContractResolvesShortLinks() throws {
        let importedTrello = TrelloCard(id: "CF-50", shortLink: "Aaaa1111", name: "[Storefront] Imported card", desc: standaloneContractDesc, lastActivity: sampleTime)
        let imported = CardSnapshot(card: importedTrello, list: .toDo)
        #expect(imported.shortLink == "Aaaa1111")

        let roundTripped = try JSONDecoder().decode(CardSnapshot.self, from: JSONEncoder().encode(imported))
        #expect(roundTripped == imported)

        let depOnShortLink = """
        Repo: acme/storefront
        Depends on: D1 Aaaa1111 merged

        ## Acceptance criteria
        - tests pass
        """

        let createToDo = ChatProposal(id: "f3a", kind: .create, after: depOnShortLink, list: .toDo, title: "[Storefront] Dependent card", why: "Depends on imported card.")
        #expect((try? validate(createToDo, project: "Storefront", cards: [imported], decisions: []).get()) != nil)

        let backlogDependent = CardSnapshot(card: "CF-51", title: "[Storefront] Move me", desc: depOnShortLink, list: .backlog)
        let moveToToDo = ChatProposal(id: "f3b", kind: .move, card: "CF-51", list: .toDo, why: "Promote.")
        #expect((try? validate(moveToToDo, project: "Storefront", cards: [imported, backlogDependent], decisions: []).get()) != nil)

        // Proposal targeting the shortLink resolves to canonical card id
        let commentByShortLink = ChatProposal(id: "f3c", kind: .comment, card: "Aaaa1111", after: "Note on imported card.", why: "Context.")
        guard case .success(let checked) = validate(commentByShortLink, project: "Storefront", cards: [imported], decisions: []) else {
            Issue.record("Expected proposal referencing shortLink to pass")
            return
        }
        #expect(checked.proposal.card == "CF-50")
    }

    @Test("F4 parseChatReply reports a shape problem when answer is null and there are no usable blocks") func nullAnswerReportsShapeProblem() {
        let nullAnswer = parseChatReply("""
        === CHAT REPLY ===
        {
          "answer": null,
          "proposals": [
            {"id": "p1", "kind": "comment", "card": "CF-10", "after": "Hi"}
          ]
        }
        === END ===
        """)
        #expect(!nullAnswer.problems.isEmpty)
        #expect(nullAnswer.proposals.count == 1)

        let nullBoth = parseChatReply("""
        === CHAT REPLY ===
        {
          "answer": null,
          "blocks": null,
          "proposals": [
            {"id": "p1", "kind": "comment", "card": "CF-10", "after": "Hi"}
          ]
        }
        === END ===
        """)
        #expect(!nullBoth.problems.isEmpty)

        let nullAndEmptyBlocks = parseChatReply("""
        === CHAT REPLY ===
        {
          "answer": null,
          "blocks": [],
          "proposals": [
            {"id": "p1", "kind": "comment", "card": "CF-10", "after": "Hi"}
          ]
        }
        === END ===
        """)
        #expect(!nullAndEmptyBlocks.problems.isEmpty)
    }

    @Test("F5 editTitle rejects conflicting after and title fields and returns one validated title") func editTitleRejectsConflictingFields() {
        let card = CardSnapshot(card: "CF-60", title: "[Storefront] Old title", desc: standaloneContractDesc, list: .toDo)

        let conflicting = ChatProposal(
            id: "f5a",
            kind: .editTitle,
            card: "CF-60",
            before: card.title,
            after: "[Storefront] Good title",
            title: "[Billing] Conflicting title",
            why: "Rename"
        )
        #expect((try? validate(conflicting, project: "Storefront", cards: [card], decisions: []).get()) == nil)

        let matching = ChatProposal(
            id: "f5b",
            kind: .editTitle,
            card: "CF-60",
            before: card.title,
            after: "[Storefront] Good title",
            title: "[Storefront] Good title",
            why: "Rename"
        )
        guard case .success(let checkedMatching) = validate(matching, project: "Storefront", cards: [card], decisions: []) else {
            Issue.record("Expected matching after/title to pass")
            return
        }
        #expect(checkedMatching.proposal.after == "[Storefront] Good title")
        #expect(checkedMatching.proposal.title == nil)

        let titleOnly = ChatProposal(
            id: "f5c",
            kind: .editTitle,
            card: "CF-60",
            before: card.title,
            after: nil,
            title: "[Storefront] Title-only rename",
            why: "Rename"
        )
        guard case .success(let checkedTitleOnly) = validate(titleOnly, project: "Storefront", cards: [card], decisions: []) else {
            Issue.record("Expected title-only editTitle to pass")
            return
        }
        #expect(checkedTitleOnly.proposal.after == "[Storefront] Title-only rename")
        #expect(checkedTitleOnly.proposal.title == nil)
    }

    @Test("F6 staleness fires when a newer or different ask comment appears while AnswerWindow.askAt stays unchanged") func stalenessDetectsChangedAskCommentWithSameWindow() {
        let windowTime = sampleTime
        let ask1Time = sampleTime.addingTimeInterval(30)
        let ask2Time = sampleTime.addingTimeInterval(90)

        let trelloCard = TrelloCard(id: "CF-45", shortLink: "CF-45", name: "[Storefront] Tax rounding", desc: standaloneContractDesc, lastActivity: sampleTime)
        let ask1 = TrelloComment(at: ask1Time, text: "Dispatcher | Sergio ask:\nRound per line?\nReply with a comment on this card; I pass it on and resume.")
        let ask2 = TrelloComment(at: ask2Time, text: "Dispatcher | Sergio ask:\nRound per invoice instead?\nReply with a comment on this card; I pass it on and resume.")

        var dispatcher = DispatcherData()
        dispatcher.cards["CF-45"] = CardState(shortLink: "CF-45", phase: .asking, phaseAt: windowTime, askAt: windowTime, resumeTo: "building")

        let firstBoard = buildSnapshot(
            trello: [TrelloList(name: "Needs you", cards: [trelloCard])],
            dispatcher: dispatcher,
            t3: nil,
            comments: ["CF-45": [ask1]],
            now: ask2Time
        )
        let secondBoard = buildSnapshot(
            trello: [TrelloList(name: "Needs you", cards: [trelloCard])],
            dispatcher: dispatcher,
            t3: nil,
            comments: ["CF-45": [ask1, ask2]],
            now: ask2Time
        )

        let savedSnap = CardSnapshot(card: trelloCard, list: .needsYou, decisions: firstBoard.decisions)
        let currentSnap = CardSnapshot(card: trelloCard, list: .needsYou, decisions: secondBoard.decisions)
        #expect(savedSnap.openAskAt == windowTime)
        #expect(currentSnap.openAskAt == windowTime)
        #expect(savedSnap.openAsk == firstBoard.decisions.first?.ask)
        #expect(currentSnap.openAsk == secondBoard.decisions.first?.ask)
        #expect(savedSnap.openAsk != currentSnap.openAsk)

        // CardSnapshot staleness fires even though AnswerWindow.askAt is unchanged
        #expect(staleness(savedSnap, current: savedSnap) == nil)
        let snapReason = staleness(savedSnap, current: currentSnap)
        #expect(snapReason != nil)
        #expect(snapReason?.contains("changed") == true)

        // Validated CheckedProposal staleness also captures openAsk and fires on the newer ask comment
        let answerProposal = ChatProposal(id: "f6", kind: .answerDecision, card: "CF-45", before: "Round per line?", after: "Round per line.", why: "Answer.")
        guard case .success(let checked) = validate(answerProposal, project: "Storefront", cards: [savedSnap], decisions: firstBoard.decisions) else {
            Issue.record("Expected answerDecision to pass")
            return
        }
        #expect(checked.snapshot?.openAskAt == windowTime)
        #expect(checked.snapshot?.openAsk == firstBoard.decisions.first?.ask)
        #expect(staleness(checked, current: savedSnap) == nil)
        #expect(staleness(checked, current: currentSnap) != nil)

        // When the decision closes, both openAskAt and openAsk become nil and staleness reports cleared
        let closedSnap = CardSnapshot(card: trelloCard, list: .needsYou, decisions: [])
        #expect(closedSnap.openAskAt == nil)
        #expect(closedSnap.openAsk == nil)
        let clearedReason = staleness(checked, current: closedSnap)
        #expect(clearedReason?.contains("cleared") == true)
    }

    @Test("CF-420 F2 a pt-BR answerDecision keeps `retry` verbatim and reaches Apply with a Portuguese why") func ptBRRetryStaysVerbatim() {
        let card = CardSnapshot(card: "CF-20", title: "[Storefront] Rounding", desc: standaloneContractDesc, list: .needsYou, openAskAt: sampleTime)
        let starting = makeDecision(cardID: "CF-20", question: "Could not start. Retry?", resumeTo: "starting")
        let translated = ChatProposal(id: "p1", kind: .answerDecision, card: "CF-20", before: starting.question, after: "tentar novamente", why: "O build falhou por um motivo passageiro.")
        #expect((try? validate(translated, project: "Storefront", cards: [card], decisions: [starting]).get()) == nil)
        let retry = ChatProposal(id: "p2", kind: .answerDecision, card: "CF-20", before: starting.question, after: "retry", why: "O build falhou por um motivo passageiro.")
        let checked = try? validate(retry, project: "Storefront", cards: [card], decisions: [starting]).get()
        #expect(checked?.proposal.after == "retry" && checked?.proposal.why == "O build falhou por um motivo passageiro.")
        // The pt-BR chat prompt tells the model so.
        let prompt = chatPrompt(material: ChatMaterial(project: "Storefront", cards: [], claude: URL(fileURLWithPath: "/usr/local/bin/claude"), support: URL(fileURLWithPath: "/tmp/s")),
                                context: ChatScreenContext(screen: "Decisions", project: "Storefront"), filesFolder: URL(fileURLWithPath: "/tmp/f"), question: "O que você faria, e por quê?", language: .ptBR)
        #expect(prompt.contains("the word `retry`, which stays exactly `retry`"))
        #expect(prompt.contains("except an `after` that must be one exact word, such as `retry`"))
    }

    @Test("CF-501 create requires Repo: and Depends on: in both Backlog and To Do")
    func createRequiresRepoAndDependsOnInBacklogAndToDo() {
        let existing = CardSnapshot(card: "CF-10", shortLink: "Aaaa1111", title: "[Storefront] Base card", desc: standaloneContractDesc, list: .toDo)

        // Backlog passes with Repo: + Depends on: none (and no ## Acceptance criteria required).
        let backlogNone = ChatProposal(
            id: "b1",
            kind: .create,
            after: "Repo: acme/storefront\nDepends on: none\n\nRough idea for later.",
            list: .backlog,
            title: "[Storefront] Backlog standalone",
            why: "Confirmed no dependencies."
        )
        #expect((try? validate(backlogNone, project: "Storefront", cards: [existing], decisions: []).get()) != nil)

        // Backlog passes with Repo: + real dependency (CF id and shortLink).
        let backlogDep = ChatProposal(
            id: "b2",
            kind: .create,
            after: "Repo: acme/storefront\nDepends on: D1 CF-10 merged\n\nFollow-up.",
            list: .backlog,
            title: "[Storefront] Backlog dependent",
            why: "Waits for CF-10."
        )
        #expect((try? validate(backlogDep, project: "Storefront", cards: [existing], decisions: []).get()) != nil)

        let backlogShortLinkDep = ChatProposal(
            id: "b3",
            kind: .create,
            after: "Repo: acme/storefront\nDepends on: D1 Aaaa1111\n\nFollow-up.",
            list: .backlog,
            title: "[Storefront] Backlog shortLink dependent",
            why: "Waits for imported card."
        )
        #expect((try? validate(backlogShortLinkDep, project: "Storefront", cards: [existing], decisions: []).get()) != nil)

        // Backlog refused when Repo: is missing, blank, or none.
        for (id, desc) in [
            ("br1", "Depends on: none\n\nMissing repo."),
            ("br2", "Repo:\nDepends on: none\n\nBlank repo."),
            ("br3", "Repo: none\nDepends on: none\n\nLiteral none repo."),
        ] {
            let p = ChatProposal(id: id, kind: .create, after: desc, list: .backlog, title: "[Storefront] Bad backlog repo", why: "Test")
            guard case .failure(let refusal) = validate(p, project: "Storefront", cards: [existing], decisions: []) else {
                Issue.record("Expected Backlog create \(id) to be refused for Repo:")
                continue
            }
            #expect(refusal.reason.contains("Repo:"))
        }

        // Backlog refused when Depends on: is missing, blank, invalid, or names an unknown card.
        for (id, desc, expectedToken) in [
            ("bd1", "Repo: acme/storefront\n\nNo depends line.", "Depends on:"),
            ("bd2", "Repo: acme/storefront\nDepends on:\n\nBlank depends.", "Depends on:"),
            ("bd3", "Repo: acme/storefront\nDepends on: nenhuma\n\nTranslated none.", "Depends on:"),
            ("bd4", "Repo: acme/storefront\nDepends on: CF-10\n\nMissing D prefix.", "Depends on:"),
            ("bd5", "Repo: acme/storefront\nDepends on: D1 CF-999\n\nUnknown card.", "CF-999"),
        ] {
            let p = ChatProposal(id: id, kind: .create, after: desc, list: .backlog, title: "[Storefront] Bad backlog dep", why: "Test")
            guard case .failure(let refusal) = validate(p, project: "Storefront", cards: [existing], decisions: []) else {
                Issue.record("Expected Backlog create \(id) to be refused for Depends on:")
                continue
            }
            #expect(refusal.reason.contains(expectedToken))
        }

        // Backlog missing both Repo: and Depends on: reports both.
        let backlogEmpty = ChatProposal(id: "b-both", kind: .create, after: "Just an idea.", list: .backlog, title: "[Storefront] Missing both", why: "Test")
        guard case .failure(let bothRefusal) = validate(backlogEmpty, project: "Storefront", cards: [existing], decisions: []) else {
            Issue.record("Expected Backlog create missing both Repo: and Depends on: to be refused")
            return
        }
        #expect(bothRefusal.reason.contains("Repo:"))
        #expect(bothRefusal.reason.contains("Depends on:"))

        // To Do also refuses blank Repo:, Repo: none, blank Depends on:, and invalid Depends on:.
        for (id, desc, expectedToken) in [
            ("tr1", "Repo:\nDepends on: none\n\n## Acceptance criteria\n- tests pass", "Repo:"),
            ("tr2", "Repo: none\nDepends on: none\n\n## Acceptance criteria\n- tests pass", "Repo:"),
            ("td1", "Repo: acme/storefront\nDepends on:\n\n## Acceptance criteria\n- tests pass", "Depends on:"),
            ("td2", "Repo: acme/storefront\nDepends on: nenhuma\n\n## Acceptance criteria\n- tests pass", "Depends on:"),
        ] {
            let p = ChatProposal(id: id, kind: .create, after: desc, list: .toDo, title: "[Storefront] Bad To Do", why: "Test")
            guard case .failure(let refusal) = validate(p, project: "Storefront", cards: [existing], decisions: []) else {
                Issue.record("Expected To Do create \(id) to be refused")
                continue
            }
            #expect(refusal.reason.contains(expectedToken))
        }

        // chatFixRequest warns not to guess or assume Depends on: none when create is refused for Repo:/Depends on:.
        let fix = chatFixRequest(problems: [], refusals: [bothRefusal])
        #expect(fix.contains("do not guess or assume `Depends on: none`"))
        #expect(fix.contains("drop the create proposal and ask the user for the missing information instead"))

        // Non-metadata refusals do not append that note.
        let nonMetaRefusal = ChatRefusal(proposalID: "m1", kind: .move, card: "CF-10", reason: "Chat cannot move a card into Done.")
        let nonMetaFix = chatFixRequest(problems: [], refusals: [nonMetaRefusal])
        #expect(!nonMetaFix.contains("do not guess or assume `Depends on: none`"))
    }

    @Test("CF-501 F2/F3 create enforces owner/repo format and strict Depends on: parsing in Backlog and To Do")
    func createEnforcesOwnerRepoAndStrictDependsOn() {
        let existing = [
            CardSnapshot(card: "CF-10", shortLink: "Aaaa1111", title: "[Storefront] Base card", desc: standaloneContractDesc, list: .toDo),
            CardSnapshot(card: "CF-11", shortLink: "Bbbb2222", title: "[Storefront] Second card", desc: standaloneContractDesc, list: .backlog),
        ]

        // Valid owner/repo (including Cherry Flow's `· Path:` suffix) and multiple strict dependencies.
        let validBacklog = ChatProposal(
            id: "v1",
            kind: .create,
            after: "Repo: acme/storefront · Path: Sources/Cart\nDepends on: D1 CF-10 merged, D2 Aaaa1111\n\nFollow-up.",
            list: .backlog,
            title: "[Storefront] Valid backlog create",
            why: "Valid."
        )
        #expect((try? validate(validBacklog, project: "Storefront", cards: existing, decisions: []).get()) != nil)

        // F2: Repo: must be owner/repo as the dispatcher reads it.
        let badRepos = [
            "Repo: storefront",
            "Repo: https://github.com/acme/storefront",
            "Repo: github.com/acme/storefront",
            "Repo: ./storefront",
            "Repo: acme/..",
            "Repo: acme/storefront\nRepo: acme/other",
        ]
        for list in [ListKind.backlog, ListKind.toDo] {
            let suffix = list == .toDo ? "\n\n## Acceptance criteria\n- tests pass" : "\n\nNotes."
            for (idx, repoHeader) in badRepos.enumerated() {
                let p = ChatProposal(
                    id: "f2-\(list.rawValue)-\(idx)",
                    kind: .create,
                    after: "\(repoHeader)\nDepends on: none\(suffix)",
                    list: list,
                    title: "[Storefront] Bad repo",
                    why: "Test"
                )
                guard case .failure(let refusal) = validate(p, project: "Storefront", cards: existing, decisions: []) else {
                    Issue.record("Expected \(list.rawValue) create with '\(repoHeader)' to be refused")
                    continue
                }
                #expect(refusal.reason.contains("Repo:"))
            }
        }

        // F3: Depends on: accepts none only as whole value and validates every entry.
        let badDeps = [
            "Depends on: none, D1 CF-10",
            "Depends on: D1 CF-10, none",
            "Depends on: D1 CF-10, CF-11",
            "Depends on: D1 CF-10 CF-11",
            "Depends on: D1 CF-10,",
            "Depends on: d1 CF-10",
            "Depends on: D1 CF-10\nDepends on: D2 CF-11",
        ]
        for list in [ListKind.backlog, ListKind.toDo] {
            let suffix = list == .toDo ? "\n\n## Acceptance criteria\n- tests pass" : "\n\nNotes."
            for (idx, depHeader) in badDeps.enumerated() {
                let p = ChatProposal(
                    id: "f3-\(list.rawValue)-\(idx)",
                    kind: .create,
                    after: "Repo: acme/storefront\n\(depHeader)\(suffix)",
                    list: list,
                    title: "[Storefront] Bad deps",
                    why: "Test"
                )
                guard case .failure(let refusal) = validate(p, project: "Storefront", cards: existing, decisions: []) else {
                    Issue.record("Expected \(list.rawValue) create with '\(depHeader)' to be refused")
                    continue
                }
                #expect(refusal.reason.contains("Depends on:"))
            }
        }
    }

    @Test("CF-501 F1 ChatCreateContext requires conversation grounding for Repo: and Depends on:")
    func createRequiresConversationGrounding() {
        let existing = [
            CardSnapshot(card: "CF-10", shortLink: "Aaaa1111", title: "[Storefront] Base card", desc: standaloneContractDesc, list: .toDo),
        ]
        let screen = ChatScreenContext(screen: "Backlog", project: "Storefront")

        // Guessing both Repo: and Depends on: none is refused in both Backlog and To Do.
        let emptyCtx = ChatCreateContext.from(
            turns: [],
            question: "Cria um card para melhorar o checkout",
            screenContext: screen,
            knownRepos: ["acme/storefront"],
            cards: existing
        )
        #expect(emptyCtx.establishedRepos.isEmpty)
        #expect(!emptyCtx.confirmedNoDependencies)

        for list in [ListKind.backlog, ListKind.toDo] {
            let desc = list == .toDo
                ? "Repo: acme/storefront\nDepends on: none\n\n## Acceptance criteria\n- tests pass"
                : "Repo: acme/storefront\nDepends on: none\n\nCheckout improvement."
            let p = ChatProposal(id: "g1", kind: .create, after: desc, list: list, title: "[Storefront] Checkout", why: "Test")
            guard case .failure(let refusal) = validate(p, project: "Storefront", cards: existing, createContext: emptyCtx) else {
                Issue.record("Expected unconfirmed \(list.rawValue) create to be refused")
                continue
            }
            #expect(refusal.reason.contains("Repo:"))
            #expect(refusal.reason.contains("Depends on:"))
        }

        // Repo given, dependencies NOT confirmed -> Depends on: none still refused.
        let repoOnlyCtx = ChatCreateContext.from(
            turns: [],
            question: "Cria um card no repo acme/storefront para melhorar o checkout",
            screenContext: screen,
            knownRepos: ["acme/storefront"],
            cards: existing
        )
        #expect(repoOnlyCtx.establishedRepos == ["acme/storefront"])
        #expect(!repoOnlyCtx.confirmedNoDependencies)

        let guessedNone = ChatProposal(
            id: "g2",
            kind: .create,
            after: "Repo: acme/storefront\nDepends on: none\n\n## Acceptance criteria\n- tests pass",
            list: .toDo,
            title: "[Storefront] Checkout",
            why: "Test"
        )
        guard case .failure(let depRefusal) = validate(guessedNone, project: "Storefront", cards: existing, createContext: repoOnlyCtx) else {
            Issue.record("Expected unconfirmed Depends on: none to be refused")
            return
        }
        #expect(depRefusal.reason.contains("Depends on:"))

        // Multi-turn clarification establishes repo + confirmed no dependencies (including short negative reply).
        let askTurn = ChatTurn(
            question: "Cria um card no Backlog para melhorar o checkout",
            context: screen,
            blocks: [.note("Qual repositório (owner/repo) devo usar e esse card depende de algum outro card?")]
        )
        let clarifiedCtx = ChatCreateContext.from(
            turns: [askTurn],
            question: "acme/storefront, não",
            screenContext: screen,
            knownRepos: ["acme/storefront"],
            cards: existing
        )
        #expect(clarifiedCtx.establishedRepos == ["acme/storefront"])
        #expect(clarifiedCtx.confirmedNoDependencies)
        #expect((try? validate(guessedNone, project: "Storefront", cards: existing, createContext: clarifiedCtx).get()) != nil)

        // Prior unrelated card lookup does not falsely establish that card as a dependency.
        let lookupTurn = ChatTurn(question: "O que o CF-10 faz?", context: screen, answer: "CF-10 trata do carrinho.")
        let unrelatedCtx = ChatCreateContext.from(
            turns: [lookupTurn],
            question: "Cria um card no acme/storefront para logs",
            screenContext: screen,
            knownRepos: ["acme/storefront"],
            cards: existing
        )
        #expect(unrelatedCtx.establishedDependencies.isEmpty)

        // GitHub URL + shortLink alias dependency grounds both CF id and shortLink.
        let depCtx = ChatCreateContext.from(
            turns: [],
            question: "Cria um card no https://github.com/acme/storefront dependendo de Aaaa1111",
            screenContext: screen,
            knownRepos: ["acme/storefront"],
            cards: existing
        )
        #expect(depCtx.establishedRepos == ["acme/storefront"])
        #expect(depCtx.establishedDependencies.contains("Aaaa1111"))
        #expect(depCtx.establishedDependencies.contains("CF-10"))
    }

    @Test("CF-501 Round 2 F7/F8/F9/F10: negated deps, exact dep set with aliases, numeric repo names, and space-separated deps")
    func round2ValidationEdgeCases() {
        let existing = [
            CardSnapshot(card: "CF-10", shortLink: "Aaaa1111", title: "[Storefront] Base card", desc: standaloneContractDesc, list: .toDo),
            CardSnapshot(card: "CF-11", shortLink: "Bbbb2222", title: "[Storefront] Second card", desc: standaloneContractDesc, list: .backlog),
        ]
        let screen = ChatScreenContext(screen: "Backlog", project: "Storefront")

        // F10: space-separated full dependency references are accepted; incomplete entries stay refused.
        for list in [ListKind.backlog, ListKind.toDo] {
            let suffix = list == .toDo ? "\n\n## Acceptance criteria\n- tests pass" : "\n\nWork."
            let spaced = ChatProposal(
                id: "f10-ok-\(list.rawValue)",
                kind: .create,
                after: "Repo: acme/storefront\nDepends on: D1 CF-10 D2 CF-11\(suffix)",
                list: list,
                title: "[Storefront] Space-separated deps",
                why: "Test"
            )
            #expect((try? validate(spaced, project: "Storefront", cards: existing).get()) != nil)

            let spacedWithStatus = ChatProposal(
                id: "f10-status-\(list.rawValue)",
                kind: .create,
                after: "Repo: acme/storefront\nDepends on: D1 CF-10 merged D2 Bbbb2222 done\(suffix)",
                list: list,
                title: "[Storefront] Space-separated deps with status",
                why: "Test"
            )
            #expect((try? validate(spacedWithStatus, project: "Storefront", cards: existing).get()) != nil)

            for bad in ["Depends on: D1 CF-10 CF-11", "Depends on: none D1 CF-10", "Depends on: D1 CF-10 none", "Depends on: D1 CF-10x"] {
                let pBad = ChatProposal(
                    id: "f10-bad",
                    kind: .create,
                    after: "Repo: acme/storefront\n\(bad)\(suffix)",
                    list: list,
                    title: "[Storefront] Bad spaced deps",
                    why: "Test"
                )
                guard case .failure(let refusal) = validate(pBad, project: "Storefront", cards: existing) else {
                    Issue.record("Expected '\(bad)' in \(list.rawValue) to be refused")
                    continue
                }
                #expect(refusal.reason.contains("Depends on:"))
            }
        }

        // F9: numeric repo names like acme/2026 are grounded; dates like 10/12 are not.
        let numericRepoCtx = ChatCreateContext.from(
            turns: [],
            question: "Cria um card no Backlog no repo acme/2026 sem dependências, entrega 10/12.",
            screenContext: screen,
            cards: existing
        )
        #expect(numericRepoCtx.establishedRepos == ["acme/2026"])
        #expect(numericRepoCtx.confirmedNoDependencies)
        let numericProposal = ChatProposal(
            id: "f9-ok",
            kind: .create,
            after: "Repo: acme/2026\nDepends on: none\n\nNumeric repo work.",
            list: .backlog,
            title: "[Storefront] Numeric repo card",
            why: "Test"
        )
        #expect((try? validate(numericProposal, project: "Storefront", cards: existing, createContext: numericRepoCtx).get()) != nil)

        // F7: negated dependency reference is excluded and does NOT confirm none.
        let negatedCtx = ChatCreateContext.from(
            turns: [],
            question: "Cria um card no repo acme/storefront. Ainda vou informar as dependências. Não dependa do CF-10.",
            screenContext: screen,
            cards: existing
        )
        #expect(negatedCtx.establishedRepos == ["acme/storefront"])
        #expect(negatedCtx.establishedDependencies.isEmpty)
        #expect(!negatedCtx.confirmedNoDependencies)

        for list in [ListKind.backlog, ListKind.toDo] {
            let suffix = list == .toDo ? "\n\n## Acceptance criteria\n- tests pass" : "\n\nWork."
            let withExcluded = ChatProposal(
                id: "f7-cf10-\(list.rawValue)",
                kind: .create,
                after: "Repo: acme/storefront\nDepends on: D1 CF-10\(suffix)",
                list: list,
                title: "[Storefront] Excluded dep",
                why: "Test"
            )
            #expect((try? validate(withExcluded, project: "Storefront", cards: existing, createContext: negatedCtx).get()) == nil)

            let withNone = ChatProposal(
                id: "f7-none-\(list.rawValue)",
                kind: .create,
                after: "Repo: acme/storefront\nDepends on: none\(suffix)",
                list: list,
                title: "[Storefront] Assumed none",
                why: "Test"
            )
            #expect((try? validate(withNone, project: "Storefront", cards: existing, createContext: negatedCtx).get()) == nil)
        }

        // F7 mixed positive + negated: keeps CF-11 and excludes CF-10.
        let mixedCtx = ChatCreateContext.from(
            turns: [],
            question: "Cria um card no acme/storefront dependendo do CF-11, mas não do CF-10.",
            screenContext: screen,
            cards: existing
        )
        #expect(mixedCtx.establishedDependencies.contains("CF-11"))
        #expect(!mixedCtx.establishedDependencies.contains("CF-10"))

        // F8: partial dependency subset refused in both Backlog and To Do; full alias-resolved set passes.
        let twoDepsCtx = ChatCreateContext.from(
            turns: [],
            question: "Cria um card no repo acme/storefront dependendo de CF-10 e CF-11.",
            screenContext: screen,
            cards: existing
        )
        for list in [ListKind.backlog, ListKind.toDo] {
            let suffix = list == .toDo ? "\n\n## Acceptance criteria\n- tests pass" : "\n\nWork."
            let onlyOne = ChatProposal(
                id: "f8-partial-\(list.rawValue)",
                kind: .create,
                after: "Repo: acme/storefront\nDepends on: D1 CF-10\(suffix)",
                list: list,
                title: "[Storefront] Missing second dep",
                why: "Test"
            )
            guard case .failure(let partialRefusal) = validate(onlyOne, project: "Storefront", cards: existing, createContext: twoDepsCtx) else {
                Issue.record("Expected partial dependency set in \(list.rawValue) to be refused")
                continue
            }
            #expect(partialRefusal.reason.contains("CF-11"))

            let fullViaAliases = ChatProposal(
                id: "f8-full-\(list.rawValue)",
                kind: .create,
                after: "Repo: acme/storefront\nDepends on: D1 Aaaa1111 D2 Bbbb2222\(suffix)",
                list: list,
                title: "[Storefront] Full deps via aliases",
                why: "Test"
            )
            #expect((try? validate(fullViaAliases, project: "Storefront", cards: existing, createContext: twoDepsCtx).get()) != nil)
        }
    }
}
