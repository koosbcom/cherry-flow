import Foundation
import Testing
@testable import CherryCore

private final class FakeChatRunner: CommandRunner, @unchecked Sendable {
    struct Call: Sendable {
        var args: [String]
        var dir: URL
        var dirFiles: Set<String>
    }

    private let lock = NSLock()
    private var responses: [@Sendable ([String], URL) -> CommandResult]
    private var recorded: [Call] = []

    init(_ responses: [@Sendable ([String], URL) -> CommandResult]) {
        self.responses = responses
    }

    var calls: [Call] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    func run(_ args: [String], in dir: URL) -> CommandResult {
        let names = Set((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [])
        lock.lock()
        let index = recorded.count
        recorded.append(Call(args: args, dir: dir, dirFiles: names))
        let handler = index < responses.count ? responses[index] : nil
        lock.unlock()
        if let handler {
            return handler(args, dir)
        }
        return CommandResult(status: 1, out: "", err: "unexpected extra call #\(index + 1)")
    }
}

private func flagValue(_ args: [String], _ flag: String) -> String? {
    guard let index = args.firstIndex(of: flag), index + 1 < args.count else { return nil }
    return args[index + 1]
}

private func flagValues(_ args: [String], _ flag: String) -> [String] {
    var values: [String] = []
    var i = 0
    while i < args.count {
        if args[i] == flag, i + 1 < args.count {
            values.append(args[i + 1])
            i += 2
        } else {
            i += 1
        }
    }
    return values
}

private func promptValue(_ args: [String]) -> String? {
    guard let sep = args.lastIndex(of: "--"), sep + 1 < args.count else { return nil }
    return args[sep + 1]
}

private func sessionFlagValue(_ args: [String]) -> String? {
    flagValue(args, "--session-id") ?? flagValue(args, "--resume")
}

private func claudeJSON(sessionID: String, result: String, isError: Bool = false) -> String {
    let payload: [String: Any] = [
        "type": "result",
        "subtype": isError ? "error_during_execution" : "success",
        "session_id": sessionID,
        "result": result,
        "is_error": isError,
    ]
    let data = try! JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
    return String(decoding: data, as: UTF8.self)
}

private func replyEnvelope(_ jsonObject: [String: Any]) -> String {
    let data = try! JSONSerialization.data(withJSONObject: jsonObject, options: [.sortedKeys])
    let body = String(decoding: data, as: UTF8.self)
    return "\(chatReplyStart)\n\(body)\n\(chatReplyEnd)"
}

private func echoReply(_ replyText: String, isError: Bool = false) -> @Sendable ([String], URL) -> CommandResult {
    { args, _ in
        let sid = sessionFlagValue(args) ?? "fallback-session"
        return CommandResult(status: 0, out: claudeJSON(sessionID: sid, result: replyText, isError: isError), err: "")
    }
}

private func makeTempSupport() throws -> URL {
    let base = FileManager.default.temporaryDirectory
        .appendingPathComponent("cherry-chat-session-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    return base
}

private func sampleCard(
    id: String = "CF-12",
    title: String = "[Storefront] Fix checkout totals",
    list: ListKind = .backlog,
    desc: String = "Old description."
) -> ChatCard {
    ChatCard(
        id: id,
        title: title,
        list: list,
        repo: "acme/storefront",
        desc: desc,
        comments: [ChatComment(at: ago(30), author: "Builder", text: "Waiting on test data.")]
    )
}

private func sampleMaterial(
    support: URL,
    cards: [ChatCard] = [sampleCard()],
    selected: String? = "CF-12",
    repoFolders: [String: URL] = ["acme/storefront": URL(fileURLWithPath: "/tmp/dev/storefront", isDirectory: true)],
    history: [String: String] = ["acme/storefront": "abc1234 Fix cart\n 1 file changed"],
    vault: URL? = URL(fileURLWithPath: "/tmp/vaults/Storefront", isDirectory: true)
) -> ChatMaterial {
    ChatMaterial(
        project: "Storefront",
        cards: cards,
        selected: selected,
        repoFolders: repoFolders,
        history: history,
        vault: vault,
        claude: URL(fileURLWithPath: "/usr/local/bin/claude"),
        support: support
    )
}

private func makeDecision(cardID: String, question: String, askAt: Date) -> Decision {
    var d = Decision(kind: .question, question: question, reason: "Needs a product choice.", askedAt: askAt)
    d.card = TaskItem(
        id: cardID,
        shortLink: cardID,
        url: URL(string: "cherryflow://card/\(cardID)")!,
        project: "Storefront",
        title: "Fix checkout totals",
        topic: nil,
        list: .needsYou,
        phase: nil,
        status: "Needs your answer",
        running: false,
        stuck: nil,
        since: askAt,
        lastActivity: nil,
        repo: nil,
        pr: nil
    )
    d.ask = TrelloComment(at: askAt, text: question)
    d.answer = .yes(AnswerWindow(askAt: askAt, phaseAt: askAt, resumeTo: "building"))
    return d
}

@Suite struct ChatSessionTests {
    @Test("S4 turn 1 uses --session-id with Board context, turn 2 uses --resume with Deliverables context and replaces files")
    func keepsSameSessionAndReplacesFilesAcrossTurns() async throws {
        let support = try makeTempSupport()
        defer { try? FileManager.default.removeItem(at: support) }

        let turn1Reply = replyEnvelope([
            "answer": "CF-12 is waiting on test data in Backlog.",
            "proposals": [],
        ])
        let turn2Reply = replyEnvelope([
            "answer": "Deliverable Checkout refresh is ready to stage.",
            "proposals": [],
        ])

        let runner = FakeChatRunner([
            echoReply(turn1Reply),
            echoReply(turn2Reply),
        ])

        var session = ChatSession(support: support)

        let material1 = sampleMaterial(
            support: support,
            cards: [
                sampleCard(id: "CF-12", title: "[Storefront] Fix checkout totals", list: .backlog, desc: "First draft."),
                sampleCard(id: "CF-13", title: "[Storefront] Old card", list: .ready, desc: "Still open."),
            ],
            selected: "CF-12"
        )
        let context1 = ChatScreenContext(screen: "Board", project: "Storefront", card: "CF-12")
        await session.ask("Why is CF-12 stuck?", context: context1, material: material1, run: runner)

        #expect(session.problem == nil)
        #expect(!session.working)
        let sessionID = try #require(session.id)
        #expect(!sessionID.isEmpty)
        #expect(session.turns.count == 1)
        #expect(session.turns[0].question == "Why is CF-12 stuck?")
        #expect(session.turns[0].context == context1)
        #expect(session.turns[0].answer == "CF-12 is waiting on test data in Backlog.")

        // Turn 2: CF-13 moved to Done (so chatFiles omits it), CF-12 updated, screen switched to Deliverables.
        let material2 = sampleMaterial(
            support: support,
            cards: [
                sampleCard(id: "CF-12", title: "[Storefront] Fix checkout totals", list: .backlog, desc: "Updated draft."),
                sampleCard(id: "CF-13", title: "[Storefront] Old card", list: .done, desc: "Finished."),
            ],
            selected: nil
        )
        let context2 = ChatScreenContext(screen: "Deliverables", project: "Storefront", deliverable: "Checkout refresh")
        await session.ask("What is left on this deliverable?", context: context2, material: material2, run: runner)

        #expect(session.problem == nil)
        #expect(!session.working)
        #expect(session.id == sessionID)
        #expect(session.turns.count == 2)
        #expect(session.turns[1].context == context2)
        #expect(session.turns[1].answer == "Deliverable Checkout refresh is ready to stage.")

        let calls = runner.calls
        #expect(calls.count == 2)

        // Turn 1 used --session-id X and Board prompt.
        #expect(calls[0].args.first == "/usr/local/bin/claude")
        #expect(flagValue(calls[0].args, "--session-id") == sessionID)
        #expect(flagValue(calls[0].args, "--resume") == nil)
        let prompt1 = try #require(promptValue(calls[0].args))
        #expect(prompt1.contains("Screen: Board"))
        #expect(prompt1.contains("Card: CF-12"))
        #expect(!prompt1.contains("Screen: Deliverables"))

        // Turn 2 used --resume X and Deliverables prompt.
        #expect(calls[1].args.first == "/usr/local/bin/claude")
        #expect(flagValue(calls[1].args, "--resume") == sessionID)
        #expect(flagValue(calls[1].args, "--session-id") == nil)
        let prompt2 = try #require(promptValue(calls[1].args))
        #expect(prompt2.contains("Screen: Deliverables"))
        #expect(prompt2.contains("Deliverable: Checkout refresh"))
        #expect(!prompt2.contains("Screen: Board"))

        // Files folder lives under <support>/chat/<session>/files/ and Turn 2 replaced Turn 1's files.
        let expectedFilesDir = support
            .appendingPathComponent("chat", isDirectory: true)
            .appendingPathComponent(sessionID, isDirectory: true)
            .appendingPathComponent("files", isDirectory: true)
        #expect(calls[0].dir.standardizedFileURL == expectedFilesDir.standardizedFileURL)
        #expect(calls[1].dir.standardizedFileURL == expectedFilesDir.standardizedFileURL)
        #expect(flagValues(calls[0].args, "--add-dir").contains(expectedFilesDir.path))
        #expect(flagValues(calls[0].args, "--add-dir").contains("/tmp/vaults/Storefront"))
        #expect(flagValues(calls[0].args, "--add-dir").contains("/tmp/dev/storefront"))

        #expect(calls[0].dirFiles.contains("CF-12.md"))
        #expect(calls[0].dirFiles.contains("CF-13.md"))
        #expect(calls[0].dirFiles.contains("history-acme-storefront.md"))
        #expect(calls[1].dirFiles.contains("CF-12.md"))
        #expect(!calls[1].dirFiles.contains("CF-13.md"))

        let updatedCardFile = try String(
            contentsOf: expectedFilesDir.appendingPathComponent("CF-12.md"),
            encoding: .utf8
        )
        #expect(updatedCardFile.contains("Updated draft."))
        #expect(!updatedCardFile.contains("First draft."))
    }

    @Test("S4 newChat empties turns, drops id, deletes proposals.json, and starts next turn with a new --session-id")
    func newChatResetsSessionAndClearsProposalsFile() async throws {
        let support = try makeTempSupport()
        defer { try? FileManager.default.removeItem(at: support) }

        let firstReply = replyEnvelope([
            "answer": "Here is the updated description.",
            "proposals": [[
                "id": "p1",
                "kind": "editText",
                "card": "CF-12",
                "before": "Old description.",
                "after": "New crisp description.",
                "why": "Clarify scope",
            ]],
        ])
        let secondReply = replyEnvelope([
            "answer": "Fresh conversation started.",
            "proposals": [],
        ])

        let runner = FakeChatRunner([
            echoReply(firstReply),
            echoReply(secondReply),
        ])

        var session = ChatSession()
        let material = sampleMaterial(support: support)
        let context = ChatScreenContext(screen: "Board", project: "Storefront", card: "CF-12")

        await session.ask("Rewrite CF-12", context: context, material: material, run: runner)
        let firstID = try #require(session.id)
        let proposalsFile = ChatProposalStore(support: support).fileURL
        #expect(FileManager.default.fileExists(atPath: proposalsFile.path))
        #expect(session.turns.count == 1)

        session.newChat()

        #expect(session.id == nil)
        #expect(session.turns.isEmpty)
        #expect(session.problem == nil)
        #expect(!session.working)
        #expect(!FileManager.default.fileExists(atPath: proposalsFile.path))

        await session.ask("Start over", context: context, material: material, run: runner)
        let secondID = try #require(session.id)
        #expect(secondID != firstID)
        #expect(session.turns.count == 1)

        let calls = runner.calls
        #expect(calls.count == 2)
        #expect(flagValue(calls[0].args, "--session-id") == firstID)
        #expect(flagValue(calls[1].args, "--session-id") == secondID)
        #expect(flagValue(calls[1].args, "--resume") == nil)
    }

    @Test("S2 proposals.json stores proposal after text before ask returns, and refused proposals stay refused with reason")
    func storesProposalsBeforeReturnAndListsRefusedProposals() async throws {
        let support = try makeTempSupport()
        defer { try? FileManager.default.removeItem(at: support) }

        let proposalReply = replyEnvelope([
            "answer": "I proposed editing CF-12 and moving CF-14.",
            "proposals": [
                [
                    "id": "edit-1",
                    "kind": "editText",
                    "card": "CF-12",
                    "before": "Old description.",
                    "after": "Rewritten checkout description with clear steps.",
                    "why": "Make requirements testable",
                ],
                [
                    "id": "move-1",
                    "kind": "move",
                    "card": "CF-14",
                    "before": "Building",
                    "list": "To Do",
                    "why": "Restart build",
                ],
            ],
        ])

        // First reply has one valid proposal and one refused proposal (CF-14 is in Building).
        // The single fix run still returns the refused move; no second fix run is ever sent.
        let runner = FakeChatRunner([
            echoReply(proposalReply),
            echoReply(proposalReply),
        ])

        var session = ChatSession(support: support)
        let material = sampleMaterial(
            support: support,
            cards: [
                sampleCard(id: "CF-12", list: .backlog, desc: "Old description."),
                sampleCard(id: "CF-14", title: "[Storefront] In flight", list: .building, desc: "Busy."),
            ]
        )
        let context = ChatScreenContext(screen: "Board", project: "Storefront", card: "CF-12")

        await session.ask("Rewrite CF-12 and move CF-14 back to To Do", context: context, material: material, run: runner)

        #expect(runner.calls.count == 2)
        #expect(session.problem == nil)
        #expect(session.turns.count == 1)

        let items = session.turns[0].proposals
        #expect(items.count == 2)
        #expect(items[0].id == "edit-1")
        #expect(items[0].state == .ready)
        #expect(items[0].proposal.after == "Rewritten checkout description with clear steps.")
        #expect(items[0].checked.snapshot?.card == "CF-12")

        #expect(items[1].id == "move-1")
        guard case .refused(let reason) = items[1].state else {
            Issue.record("Expected refused state, got \(items[1].state)")
            return
        }
        #expect(reason.contains("Building"))

        // Verify proposals.json exists on disk and contains the exact after text and refused item.
        let store = ChatProposalStore(support: support)
        #expect(FileManager.default.fileExists(atPath: store.fileURL.path))
        let rawJSON = try String(contentsOf: store.fileURL, encoding: .utf8)
        #expect(rawJSON.contains("Rewritten checkout description with clear steps."))

        let stored = try store.load()
        #expect(stored == items)
    }

    @Test("Bad first reply triggers exactly one fix run and uses the corrected proposals")
    func badFirstReplyTriggersSingleFixRun() async throws {
        let support = try makeTempSupport()
        defer { try? FileManager.default.removeItem(at: support) }

        let badFirstReply = "Sure, I will edit CF-12 for you."
        let fixedReply = replyEnvelope([
            "answer": "Here is the fixed edit for CF-12.",
            "proposals": [[
                "id": "p1",
                "kind": "editText",
                "card": "CF-12",
                "before": "Old description.",
                "after": "Corrected description text.",
                "why": "Fixed format",
            ]],
        ])

        let runner = FakeChatRunner([
            echoReply(badFirstReply),
            echoReply(fixedReply),
        ])

        var session = ChatSession(support: support)
        let material = sampleMaterial(support: support)
        let context = ChatScreenContext(screen: "Board", project: "Storefront", card: "CF-12")

        await session.ask("Rewrite CF-12", context: context, material: material, run: runner)

        #expect(runner.calls.count == 2)
        #expect(session.problem == nil)
        #expect(session.turns.count == 1)

        // First call used --session-id X; fix call resumed X with the fix marker.
        let sessionID = try #require(session.id)
        #expect(flagValue(runner.calls[0].args, "--session-id") == sessionID)
        #expect(flagValue(runner.calls[1].args, "--resume") == sessionID)
        #expect(flagValue(runner.calls[1].args, "--session-id") == nil)
        let fixPrompt = try #require(promptValue(runner.calls[1].args))
        #expect(fixPrompt.contains(fixMarker))
        #expect(fixPrompt.contains(chatReplyStart))

        // Corrected proposal is on the turn and saved in proposals.json.
        #expect(session.turns[0].answer == "Here is the fixed edit for CF-12.")
        #expect(session.turns[0].proposals.count == 1)
        #expect(session.turns[0].proposals[0].state == .ready)
        #expect(session.turns[0].proposals[0].proposal.after == "Corrected description text.")

        let stored = try ChatProposalStore(support: support).load()
        #expect(stored.count == 1)
        #expect(stored[0].proposal.after == "Corrected description text.")
    }

    @Test("Refused first proposal triggers one fix run whose corrected proposal becomes ready")
    func refusedFirstProposalFixedInOneRetry() async throws {
        let support = try makeTempSupport()
        defer { try? FileManager.default.removeItem(at: support) }

        let refusedFirst = replyEnvelope([
            "answer": "Moving CF-12 to Done.",
            "proposals": [[
                "id": "m1",
                "kind": "move",
                "card": "CF-12",
                "before": "Backlog",
                "list": "Done",
                "why": "Mark finished",
            ]],
        ])
        let fixedSecond = replyEnvelope([
            "answer": "Moving CF-12 to Discarded instead.",
            "proposals": [[
                "id": "m1",
                "kind": "move",
                "card": "CF-12",
                "before": "Backlog",
                "list": "Discarded",
                "why": "No longer needed",
            ]],
        ])

        let runner = FakeChatRunner([
            echoReply(refusedFirst),
            echoReply(fixedSecond),
        ])

        var session = ChatSession(support: support)
        let material = sampleMaterial(support: support)
        let context = ChatScreenContext(screen: "Board", project: "Storefront", card: "CF-12")

        await session.ask("Close CF-12", context: context, material: material, run: runner)

        #expect(runner.calls.count == 2)
        let fixPrompt = try #require(promptValue(runner.calls[1].args))
        #expect(fixPrompt.contains("Refused proposals:"))
        #expect(fixPrompt.contains("m1"))

        #expect(session.problem == nil)
        #expect(session.turns.count == 1)
        #expect(session.turns[0].proposals.count == 1)
        #expect(session.turns[0].proposals[0].state == .ready)
        #expect(session.turns[0].proposals[0].proposal.list == .discarded)

        let stored = try ChatProposalStore(support: support).load()
        #expect(stored.count == 1)
        #expect(stored[0].state == .ready)
        #expect(stored[0].proposal.list == .discarded)
    }

    @Test("Fix run never repeats a second time even when the fix reply is still malformed")
    func neverSendsSecondFixInATurn() async throws {
        let support = try makeTempSupport()
        defer { try? FileManager.default.removeItem(at: support) }

        let runner = FakeChatRunner([
            echoReply("No markers here"),
            echoReply("\(chatReplyStart)\n{not json\n\(chatReplyEnd)"),
        ])

        var session = ChatSession(support: support)
        let material = sampleMaterial(support: support)
        let context = ChatScreenContext(screen: "Board", project: "Storefront", card: "CF-12")

        await session.ask("Help with CF-12", context: context, material: material, run: runner)

        #expect(runner.calls.count == 2)
        #expect(session.problem != nil)
        #expect(session.turns.isEmpty)
        #expect(!session.working)
    }

    @Test("Runner exiting 1 sets problem and leaves earlier turns untouched")
    func runnerExitOneSetsProblemAndKeepsEarlierTurns() async throws {
        let support = try makeTempSupport()
        defer { try? FileManager.default.removeItem(at: support) }

        let turn1Reply = replyEnvelope([
            "answer": "Turn 1 answer stays intact.",
            "proposals": [[
                "id": "p1",
                "kind": "comment",
                "card": "CF-12",
                "after": "Noted.",
                "why": "Record finding",
            ]],
        ])

        let runner = FakeChatRunner([
            echoReply(turn1Reply),
            { _, _ in CommandResult(status: 1, out: "", err: "claude exited unexpectedly") },
        ])

        var session = ChatSession(support: support)
        let material = sampleMaterial(support: support)
        let context1 = ChatScreenContext(screen: "Board", project: "Storefront", card: "CF-12")
        let context2 = ChatScreenContext(screen: "Deliverables", project: "Storefront", deliverable: "Checkout refresh")

        await session.ask("First question", context: context1, material: material, run: runner)
        let savedTurns = session.turns
        let savedID = try #require(session.id)
        #expect(savedTurns.count == 1)
        #expect(session.problem == nil)

        await session.ask("Second question", context: context2, material: material, run: runner)

        #expect(session.problem?.contains("claude exited unexpectedly") == true)
        #expect(!session.working)
        #expect(session.turns == savedTurns)
        #expect(session.id == savedID)

        // Turn 1's stored proposal is still in proposals.json.
        let stored = try ChatProposalStore(support: support).load()
        #expect(stored.count == 1)
        #expect(stored[0].proposal.after == "Noted.")
    }

    @Test("Claude JSON error flag and fix-run exit 1 both set problem and leave earlier turns untouched")
    func errorFlagAndFixRunFailureKeepEarlierTurns() async throws {
        let support = try makeTempSupport()
        defer { try? FileManager.default.removeItem(at: support) }

        let turn1Reply = replyEnvelope([
            "answer": "Initial turn.",
            "proposals": [],
        ])

        let runner = FakeChatRunner([
            echoReply(turn1Reply),
            echoReply("Rate limit reached.", isError: true),
            echoReply("missing markers"),
            { _, _ in CommandResult(status: 1, out: "", err: "fix run crashed") },
        ])

        var session = ChatSession(support: support)
        let material = sampleMaterial(support: support)
        let context = ChatScreenContext(screen: "Board", project: "Storefront", card: "CF-12")

        await session.ask("Turn 1", context: context, material: material, run: runner)
        let savedTurns = session.turns
        #expect(savedTurns.count == 1)

        await session.ask("Turn 2 error flag", context: context, material: material, run: runner)
        #expect(session.problem == "Rate limit reached.")
        #expect(session.turns == savedTurns)

        await session.ask("Turn 3 fix fails", context: context, material: material, run: runner)
        #expect(session.problem == "fix run crashed")
        #expect(session.turns == savedTurns)
        #expect(!session.working)
    }

    @Test("Turn 1 failure keeps session id nil so retry starts with --session-id")
    func turnOneFailureDoesNotLockSessionID() async throws {
        let support = try makeTempSupport()
        defer { try? FileManager.default.removeItem(at: support) }

        let okReply = replyEnvelope([
            "answer": "Recovered on retry.",
            "proposals": [],
        ])
        let runner = FakeChatRunner([
            { _, _ in CommandResult(status: 1, out: "", err: "temporary error") },
            echoReply(okReply),
        ])

        var session = ChatSession(support: support)
        let material = sampleMaterial(support: support)
        let context = ChatScreenContext(screen: "Board", project: "Storefront", card: "CF-12")

        await session.ask("First try", context: context, material: material, run: runner)
        #expect(session.id == nil)
        #expect(session.turns.isEmpty)
        #expect(session.problem != nil)

        await session.ask("Retry", context: context, material: material, run: runner)
        #expect(session.problem == nil)
        #expect(session.turns.count == 1)
        #expect(session.id != nil)
        #expect(flagValue(runner.calls[1].args, "--session-id") == session.id)
        #expect(flagValue(runner.calls[1].args, "--resume") == nil)
    }

    @Test("Multi-turn proposals keep unique ids and accumulate in proposals.json")
    func multiTurnProposalsDisambiguateIDs() async throws {
        let support = try makeTempSupport()
        defer { try? FileManager.default.removeItem(at: support) }

        let reply1 = replyEnvelope([
            "answer": "First proposal.",
            "proposals": [[
                "kind": "comment",
                "card": "CF-12",
                "after": "Comment from turn 1.",
                "why": "Turn 1",
            ]],
        ])
        let reply2 = replyEnvelope([
            "answer": "Second proposal.",
            "proposals": [[
                "kind": "comment",
                "card": "CF-12",
                "after": "Comment from turn 2.",
                "why": "Turn 2",
            ]],
        ])

        let runner = FakeChatRunner([echoReply(reply1), echoReply(reply2)])
        var session = ChatSession(support: support)
        let material = sampleMaterial(support: support)
        let context = ChatScreenContext(screen: "Board", project: "Storefront", card: "CF-12")

        await session.ask("Turn 1", context: context, material: material, run: runner)
        await session.ask("Turn 2", context: context, material: material, run: runner)

        #expect(session.turns.count == 2)
        let id1 = session.turns[0].proposals[0].id
        let id2 = session.turns[1].proposals[0].id
        #expect(id1 == "p1")
        #expect(id2 != id1)

        let stored = try ChatProposalStore(support: support).load()
        #expect(stored.count == 2)
        #expect(stored.map(\.id) == [id1, id2])
        #expect(stored.map(\.proposal.after) == ["Comment from turn 1.", "Comment from turn 2."])
    }

    @Test("Explain blocks and open decisions are preserved and round-tripped in ChatProposalStore")
    func explainBlocksAndDecisionProposals() async throws {
        let support = try makeTempSupport()
        defer { try? FileManager.default.removeItem(at: support) }

        let askTime = Date(timeIntervalSince1970: 1_796_731_200.375)
        let decision = makeDecision(cardID: "CF-12", question: "Keep old drafts?", askAt: askTime)

        let reply = replyEnvelope([
            "blocks": [
                ["type": "verdict", "tone": "good", "text": "You can answer CF-12 now."],
            ],
            "proposals": [[
                "id": "ans-1",
                "kind": "answerDecision",
                "card": "CF-12",
                "after": "No, discard them on New chat.",
                "why": "Matches Sergio's decision",
            ]],
        ])

        let runner = FakeChatRunner([echoReply(reply)])
        var session = ChatSession(support: support)
        let material = sampleMaterial(support: support)
        let context = ChatScreenContext(screen: "Decisions", project: "Storefront", decisionCard: "CF-12")

        await session.ask("Answer CF-12 with no", context: context, material: material, decisions: [decision], run: runner)

        #expect(session.problem == nil)
        #expect(session.turns.count == 1)
        #expect(session.turns[0].blocks?.count == 1)
        #expect(session.turns[0].proposals.count == 1)
        #expect(session.turns[0].proposals[0].state == .ready)

        let store = ChatProposalStore(support: support)
        let loaded = try #require(try store.proposal(id: "ans-1"))
        #expect(loaded.checked.snapshot?.openAskAt == askTime)
        #expect(loaded.checked.snapshot?.openAsk == decision.ask)
        #expect(staleness(loaded.checked, current: loaded.checked.snapshot) == nil)
    }

    @Test("ChatProposalStore round-trips all proposal states and clear removes proposals.json")
    func proposalStoreRoundTripsAllStatesAndClears() throws {
        let support = try makeTempSupport()
        defer { try? FileManager.default.removeItem(at: support) }

        let store = ChatProposalStore(support: support)
        #expect(try store.load().isEmpty)

        let states: [ChatProposalState] = [
            .ready,
            .applying,
            .applied,
            .stale,
            .refused("Card is in Building."),
            .failed("Network offline."),
        ]
        let items = states.enumerated().map { index, state in
            ChatProposalItem(
                checked: CheckedProposal(
                    proposal: ChatProposal(
                        id: "p\(index + 1)",
                        kind: .comment,
                        card: "CF-12",
                        after: "Body \(index + 1)",
                        why: "Why \(index + 1)"
                    ),
                    snapshot: CardSnapshot(
                        card: "CF-12",
                        title: "[Storefront] Fix checkout totals",
                        desc: "Old description.",
                        list: .backlog
                    )
                ),
                state: state
            )
        }

        try store.save(items)
        #expect(FileManager.default.fileExists(atPath: store.fileURL.path))
        #expect(try store.load() == items)
        #expect(try store.proposal(id: "p5")?.state == .refused("Card is in Building."))

        store.clear()
        #expect(!FileManager.default.fileExists(atPath: store.fileURL.path))
        #expect(try store.load().isEmpty)

        // Calling clear again when the file is already absent is a no-op.
        store.clear()
        #expect(!FileManager.default.fileExists(atPath: store.fileURL.path))
    }

    @Test("Save failure sets problem and never exposes unstored proposals on turns")
    func proposalSaveFailureDoesNotExposeUnstoredProposals() async throws {
        let support = try makeTempSupport()
        defer { try? FileManager.default.removeItem(at: support) }

        // Put a directory where proposals.json must be written so atomic file write fails.
        let blockingDir = ChatProposalStore(support: support).fileURL
        try FileManager.default.createDirectory(at: blockingDir, withIntermediateDirectories: true)

        let reply = replyEnvelope([
            "answer": "Ready to edit CF-12.",
            "proposals": [[
                "id": "p1",
                "kind": "editText",
                "card": "CF-12",
                "before": "Old description.",
                "after": "Never shown without saving.",
                "why": "Update text",
            ]],
        ])
        let runner = FakeChatRunner([echoReply(reply)])
        var session = ChatSession(support: support)
        let material = sampleMaterial(support: support)
        let context = ChatScreenContext(screen: "Board", project: "Storefront", card: "CF-12")

        await session.ask("Edit CF-12", context: context, material: material, run: runner)

        #expect(session.problem != nil)
        #expect(session.turns.isEmpty)
        #expect(session.id == nil)
        #expect(!session.working)
    }

    @Test("Pre-seeded session id uses --session-id on turn 1 and --resume on turn 2")
    func preSeededSessionIDUsesSessionIDThenResume() async throws {
        let support = try makeTempSupport()
        defer { try? FileManager.default.removeItem(at: support) }

        let reply = replyEnvelope(["answer": "Done.", "proposals": []])
        let runner = FakeChatRunner([echoReply(reply), echoReply(reply)])
        var session = ChatSession(id: "session-x", support: support)
        let material = sampleMaterial(support: support)

        await session.ask("Turn 1", context: ChatScreenContext(screen: "Board", project: "Storefront"), material: material, run: runner)
        await session.ask("Turn 2", context: ChatScreenContext(screen: "Deliverables", project: "Storefront"), material: material, run: runner)

        #expect(flagValue(runner.calls[0].args, "--session-id") == "session-x")
        #expect(flagValue(runner.calls[0].args, "--resume") == nil)
        #expect(flagValue(runner.calls[1].args, "--resume") == "session-x")
        #expect(flagValue(runner.calls[1].args, "--session-id") == nil)
    }

    @Test("Adopted session id from Claude JSON aligns files folder and cleans up on newChat")
    func adoptedSessionIDAlignsFolderAndCleansUp() async throws {
        let support = try makeTempSupport()
        defer { try? FileManager.default.removeItem(at: support) }

        let reply = replyEnvelope(["answer": "Adopted.", "proposals": []])
        let runner = FakeChatRunner([
            { _, _ in CommandResult(status: 0, out: claudeJSON(sessionID: "server-session-42", result: reply), err: "") },
            echoReply(reply),
        ])

        var session = ChatSession(support: support)
        let material = sampleMaterial(support: support)
        let context = ChatScreenContext(screen: "Board", project: "Storefront", card: "CF-12")

        await session.ask("Turn 1", context: context, material: material, run: runner)
        #expect(session.id == "server-session-42")
        let alignedFiles = ChatSession.filesFolder(support: support, session: "server-session-42")
        #expect(FileManager.default.fileExists(atPath: alignedFiles.appendingPathComponent("CF-12.md").path))

        await session.ask("Turn 2", context: context, material: material, run: runner)
        #expect(flagValue(runner.calls[1].args, "--resume") == "server-session-42")

        session.newChat()
        let chatDir = support.appendingPathComponent("chat", isDirectory: true)
        let remaining = (try? FileManager.default.contentsOfDirectory(atPath: chatDir.path)) ?? []
        #expect(remaining.isEmpty)
    }
}
