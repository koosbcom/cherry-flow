import Foundation
import Testing
@testable import CherryCore

// CF-647: the Operator end to end, from what the dispatcher writes to the model the app shows. The `dispatcher-*`
// fixtures are written by `kits/native-agents/e2e.test.mjs` (the kit applied to the fixture dispatcher), which checks
// them byte for byte; `project-rules-on.json` is what the app writes and that test feeds to the kit. Every sample is invented.

private let folder = packageRoot.appendingPathComponent("Tests/CherryCoreTests/Fixtures/operator")
private func fixture(_ name: String) throws -> Data { try Data(contentsOf: folder.appendingPathComponent(name)) }
private func text(_ name: String) throws -> String { String(decoding: try fixture(name), as: UTF8.self) }

private let board = "5f00000000000000000000a1"
private let project = "Garden Office"
/// The dispatcher's runs: S1 answered at 10:00, S3 escalated at 11:00, on 2026-12-28 (UTC).
private let afterRuns = operatorDate("2026-12-28T12:00:00Z")!
private let s1Answer = operatorDate("2026-12-28T10:04:00Z")!
private let s3Ask = operatorDate("2026-12-28T11:06:00Z")!

/// The cards of these scenarios as the store shows them: CF-9101 asked the S1 question, CF-9102 the S3 one.
private func card(_ shortLink: String, _ title: String) -> TrelloCard {
    TrelloCard(id: "id-\(shortLink)", shortLink: shortLink, name: "[\(project)] \(title)", desc: "Repo: example/garden", lastActivity: afterRuns)
}

/// The S3 ask as the dispatcher posts it on the card: signed, with its closing line.
private func askComment() throws -> TrelloComment {
    let ask = try text("dispatcher-s3-ask.txt").trimmingCharacters(in: .newlines)
    return TrelloComment(at: s3Ask, text: "Dispatcher | Sergio ask: \(ask)\nReply with a comment on this card; I pass it on and resume.")
}

/// Stands in for the app's Chat: records what the Split button did, and whether anything was sent.
@MainActor private final class Chat: ChatPrefilling {
    var chatOpen = false
    var chatDraft = ""
    var chatProject: String?
    var sent: [String] = []
    func askChat(_ question: String) async { sent.append(question) }
    func newChat(changingTo project: String?) { chatProject = project; chatDraft = "" }
}

@Suite struct OperatorEndToEndTests {
    @Test("S1 technical question answered without notification") func s1() throws {
        // The rules book with the Operator switched on writes the file the kit reads in e2e.test.mjs.
        var rules = ProjectRules()
        rules.setOperator(true, now: Date(timeIntervalSinceReferenceDate: 820_141_200))
        var book = ProjectRulesBook()
        book[project] = rules
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cf647-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("project-rules.json")
        try book.save(url: url)
        let written = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? NSDictionary)
        let kitReads = try #require(try JSONSerialization.jsonObject(with: fixture("project-rules-on.json")) as? NSDictionary)
        #expect(written == kitReads)
        #expect((written[project] as? [String: Any])?["operator"] as? Bool == true)

        // The comments the dispatcher posted while the Operator answered: no ask among them.
        let posted = try JSONDecoder().decode([String].self, from: fixture("dispatcher-s1-comments.json"))
        #expect(posted.contains { $0.hasPrefix("Dispatcher | Operator answer: Use the existing retry helper.\nEvidence:\n- ") })
        let comments = posted.enumerated().map { TrelloComment(at: s1Answer.addingTimeInterval(Double($0.offset)), text: $0.element) }
        #expect(latestAsk(comments) == nil)

        // The card goes on building, so the Decisions list made from those comments is empty and nothing is notified.
        let lists = [TrelloList(name: "Building", cards: [card("CF-9101", "Retry helper")]), TrelloList(name: "Needs Sergio", cards: [])]
        let data = DispatcherData(cards: ["id-CF-9101": CardState(shortLink: "CF-9101", repo: "example/garden", phase: .building,
                                                                   phaseAt: s1Answer, builder: "cf-builder", business: project)])
        let snapshot = buildSnapshot(trello: lists, dispatcher: data, t3: nil, comments: ["id-CF-9101": comments], now: afterRuns)
        #expect(snapshot.decisions().isEmpty)
        #expect(snapshot.tasks.first?.list == .building)

        // The run line says answered, on the card's board.
        let runs = parseOperatorRuns(try fixture("dispatcher-s1-runs.jsonl"))
        #expect(runs.map(\.outcome) == [.answered])
        #expect(runs.first?.board == board && runs.first?.card == "CF-9101")
    }

    @Test("S2 Operator screen en and pt-BR with Change this", arguments: ["en", "pt-BR"]) func s2(language: String) throws {
        // The dispatcher's two runs, after the contract's example runs (which carry a reason each).
        let data = try fixture("dispatcher-s1-runs.jsonl") + fixture("dispatcher-s3-runs.jsonl") + fixture("runs.jsonl")
        let runs = parseOperatorRuns(data)
        #expect(runs.count == 6) // op-4 is a broken line and is skipped
        let dispatcher = DispatcherData(cards: [
            "id-CF-9101": CardState(shortLink: "CF-9101", phase: .building),
            "id-CF-9102": CardState(shortLink: "CF-9102", phase: .done),
        ])
        let open = OperatorBoard(id: board, cards: ["id-CF-9101", "CF-9101", "id-CF-9102", "CF-9102"])
        let hook = try catalogHook(language)
        let screen = withCoreText(hook) { operatorScreen(runs: runs, dispatcher: dispatcher, board: open, now: afterRuns) }
        let pt = language == "pt-BR"
        #expect(screen.header == (pt ? "Resolvidas em 14 dias: 2 de 6 (33%)" : "Resolved in 14 days: 2 of 6 (33%)"))
        #expect(screen.rows.map(\.card) == ["CF-9102", "CF-9101", "CF-9005", "CF-9003", "CF-9002", "CF-9001"])

        // S1's run: the answer with its evidence, and 'Change this' while the card is building.
        let answered = try #require(screen.rows.first { $0.card == "CF-9101" })
        #expect(answered.result == (pt ? "Respondida" : "Answered"))
        #expect(answered.replyTitle == (pt ? "Resposta" : "Answer") && answered.reply == "Use the existing retry helper.")
        #expect(answered.evidence == ["Sources/Net/Retry.swift:12 retry(times:delay:) is used by three callers.",
                                      "Tests/NetTests/RetryTests.swift covers it."])
        #expect(answered.question == "Builder asks: use the existing retry helper or add a new one?")
        #expect(answered.changeThis == .available && answered.target == "id-CF-9101")
        #expect(operatorChange(answered, text: "Add a new helper with jitter instead.\n") == .success("override: Add a new helper with jitter instead."))

        // S3's run: the recommendation with its evidence; its card is Done, so 'Change this' is off and sends nothing.
        let escalated = try #require(screen.rows.first { $0.card == "CF-9102" })
        #expect(escalated.result == (pt ? "Trazida para você" : "Brought to you"))
        #expect(escalated.replyTitle == (pt ? "Recomendação" : "Recommendation"))
        #expect(escalated.reply == "Charge by file; pages vary too much between customers.")
        #expect(escalated.evidence == ["Sources/Export/Exporter.swift:40 writes one file per order."])
        #expect(escalated.options == ["Charge by file", "Charge by page"])
        let doneWhy = pt ? "O cartão não está com o builder nem nas verificações agora, então o dispatcher não o leria."
            : "The card is not with the builder or the checks now, so the dispatcher would not read it."
        #expect(escalated.changeThis == .unavailable(doneWhy))
        #expect(operatorChange(escalated, text: "Charge by page.") == .failure(OperatorChangeRefusal(reason: doneWhy)))

        // The reason: the dispatcher writes none for an answer or an escalation, so the screen shows the run's own when it has one.
        #expect(answered.reason == nil && escalated.reason == nil)
        let reasoned = try #require(screen.rows.first { $0.card == "CF-9001" })
        #expect(reasoned.reason == "The repo already has a retry helper with tests.")
        #expect(reasoned.evidence == ["Sources/Net/Retry.swift:12 retry(times:delay:)"])
    }

    @MainActor @Test("S3 each recommendation button does what it says") func s3() async throws {
        let ask = try askComment()
        let lists = [TrelloList(name: "Needs Sergio", cards: [card("CF-9102", "Export")])]
        let data = DispatcherData(cards: ["id-CF-9102": CardState(shortLink: "CF-9102", repo: "example/garden", phase: .asking, phaseAt: s3Ask,
                                                                   askAt: s3Ask, builder: "cf-builder", business: project, resumeTo: "building")])
        let snapshot = buildSnapshot(trello: lists, dispatcher: data, t3: nil, comments: ["id-CF-9102": [ask]], now: afterRuns)
        #expect(snapshot.decisions().count == 1)
        let d = try #require(snapshot.decisions().first)
        #expect(d.fromOperator && d.kind == .question)
        #expect(d.question == "Charge the new export by page or by file?")

        // The recommendation and each option reply with exactly the text on the button, and each can be sent now.
        let run = try #require(parseOperatorRuns(try fixture("dispatcher-s3-runs.jsonl")).first)
        let recommended = try #require(d.recommended)
        #expect(recommended.action == .copyAndOpen(try #require(run.recommendation)))
        let replies = d.alternatives.filter { if case .copyAndOpen = $0.action { true } else { false } }
        #expect(replies.map(\.action) == run.options.map { .copyAndOpen($0) })
        #expect(replies.map(\.label) == run.options)
        for option in [recommended] + replies { #expect(d.offers(option), "\(option.label)") }

        // Split opens the project's Chat with the proposal, and sends nothing.
        let splits = d.alternatives.filter { if case .openChat = $0.action { true } else { false } }
        #expect(splits.count == 1)
        let split = try #require(splits.first)
        #expect(split.label == "Split into cards in Chat")
        guard case .openChat(let chatProject, let draft) = split.action else { Issue.record("Split does not open the Chat"); return }
        #expect(chatProject == project && draft == run.split)
        let chat = Chat()
        prefillChat(chat, project: chatProject, draft: draft)
        #expect(chat.chatOpen && chat.chatDraft == "Ship export without billing first, then a card for billing.")
        await Task.yield()
        #expect(chat.sent.isEmpty)
        // After them, the card's own buttons: no pull request yet, so only Open card.
        #expect(d.alternatives.last?.action == .openCard)
        #expect(d.alternatives.count == run.options.count + 2)
    }
}
