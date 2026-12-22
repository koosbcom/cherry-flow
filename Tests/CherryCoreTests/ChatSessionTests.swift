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
    @Test("Chat on every screen retries a weekly limit with its transcript and attachment copies", arguments: ChatAppScreen.allCases)
    func weeklyLimitUsesReadOnlyBackup(_ screen: ChatAppScreen) async throws {
        let support = try makeTempSupport()
        defer { try? FileManager.default.removeItem(at: support) }
        let original = support.appendingPathComponent("note.txt")
        try "Example deployment notes".write(to: original, atomically: true, encoding: .utf8)
        let attachment = ChatAttachment(name: "note.txt", path: original.path, bytes: 24)
        let context = chatContext(screen: screen, project: "Storefront", openTask: "CF-12", pickedDecision: "CF-12", pickedDeliverable: "CF-12")
        let material = sampleMaterial(support: support)
        let limit = "You've hit your weekly limit · resets Dec 22 at 11am (America/Sao_Paulo)"
        let primary = FakeChatRunner([
            echoReply(replyEnvelope(["answer": "Earlier reply", "proposals": []])),
            echoReply(limit, isError: true),
        ])
        var session = ChatSession()
        let first = await session.ask("Earlier question", context: context, material: material, attachments: [attachment], run: primary)
        #expect(first == .answered)
        let earlierCopy = try #require(session.turns.first?.attachments.first?.path)
        let priorID = session.id
        let pick = ModelPick(provider: "codex", model: "codex-sample", effort: .medium)
        let backup = try #require(ChatBackup(chain: [pick], executable: "/fake/codex", materialReader: "/fake/cherry") { args, dir, input in
            let prompt = String(decoding: input, as: UTF8.self)
            #expect(args.first == "/fake/codex")
            #expect(flagValue(args, "--sandbox") == "read-only")
            #expect(flagValue(args, "--model") == "codex-sample")
            #expect(args.contains("model_reasoning_effort=\"medium\""))
            #expect(!args.contains { $0.hasPrefix("include_apply_patch_tool=") })
            for setting in ["--ignore-user-config", "--ignore-rules", "--ephemeral", "--no-subagents", "approval_policy=\"never\"",
                            "features.shell_tool=false", "features.unified_exec=false", "features.apps=false", "web_search=\"disabled\""] {
                #expect(args.contains(setting))
            }
            #expect(prompt.contains("Earlier question"))
            #expect(prompt.contains("Earlier reply"))
            #expect(prompt.contains(earlierCopy))
            #expect(args.contains { $0.hasPrefix("mcp_servers=") && $0.contains(earlierCopy) })
            let copies = (try? FileManager.default.contentsOfDirectory(atPath: dir.appendingPathComponent("attachments").path)) ?? []
            #expect(copies.count == 2)
            let reply = replyEnvelope(["answer": "Backup reply", "proposals": []])
            let event = "{\"type\":\"item.completed\",\"item\":{\"type\":\"agent_message\",\"text\":\(chatJSON(reply))}}"
            return CommandResult(status: 0, out: event + "\n{\"type\":\"turn.completed\"}\n", err: "")
        })
        let pending = session.begin("Retry this decision", context: context, attachments: [attachment])
        let retried = await session.ask("Retry this decision", context: context, material: material, attachments: [attachment], backup: backup, run: primary)
        #expect(retried == .answered)
        #expect(session.id == priorID)
        #expect(session.turns.count == 2)
        #expect(session.turns.last?.id == pending)
        #expect(session.turns.last?.answer == "Backup reply")
        #expect(session.turns.last?.backupProvider == "Codex")
        #expect(session.turns.last?.attachments.first?.path != original.path)
        #expect(session.usingBackup)
        let followUp = await session.ask("Continue", context: context, material: material, backup: backup, run: primary)
        #expect(followUp == .answered)
        #expect(primary.calls.count == 2)
        session.newChat()
        #expect(!session.usingBackup)
    }

    @Test("Codex startup errors identify rejected options without exposing the diagnostic")
    func rejectedBackupOption() {
        let rejected = CommandResult(status: 1, out: "", err: "Error: unknown configuration field `example` for -c/--config.")
        #expect(ChatBackup.failureMessage(rejected) == "Codex rejected one of Cherry Flow's backup launch options.")
    }

    @Test("An ordinary Claude error restores the draft without launching the backup")
    func ordinaryChatErrorDoesNotRetry() async throws {
        let support = try makeTempSupport()
        defer { try? FileManager.default.removeItem(at: support) }
        let context = ChatScreenContext(screen: "decisions", project: "Storefront")
        let primary = FakeChatRunner([echoReply("Context window exceeded", isError: true)])
        let pick = ModelPick(provider: "codex", model: "codex-sample")
        let backup = try #require(ChatBackup(chain: [pick], executable: "/fake/codex", materialReader: "/fake/cherry") { _, _, _ in
            Issue.record("An ordinary error must never use another provider.")
            return CommandResult(status: 1, out: "", err: "")
        })
        var session = ChatSession()
        let outcome = await session.ask("Try this", context: context, material: sampleMaterial(support: support), backup: backup, run: primary)
        #expect(outcome == .failed(question: "Try this"))
        #expect(session.problem == "Context window exceeded")
        #expect(session.turns.isEmpty)
    }

    @Test("The backup material reader serves only approved regular files and has no write tool")
    func backupReadsOnlyPreparedMaterial() throws {
        let folder = try makeTempSupport()
        defer { try? FileManager.default.removeItem(at: folder) }
        let approved = folder.appendingPathComponent("approved.txt")
        let other = folder.appendingPathComponent("other.txt")
        let symbolic = folder.appendingPathComponent("shortcut.txt")
        try "approved content".write(to: approved, atomically: true, encoding: .utf8)
        try "other content".write(to: other, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: symbolic, withDestinationURL: other)
        let reader = ChatMaterialReader(folder: folder, paths: [approved.path, symbolic.path])
        func call(_ tool: String, path: String) throws -> String {
            let params = "{\"name\":\(chatJSON(tool)),\"arguments\":{\"path\":\(chatJSON(path))}}"
            let request = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":\(params)}"
            return String(decoding: try #require(reader.handle(request)), as: UTF8.self)
        }
        #expect(try call("read", path: approved.path).contains("approved content"))
        #expect(try call("read", path: other.path).contains("isError"))
        #expect(try call("read", path: symbolic.path).contains("isError"))
        #expect(try call("write", path: approved.path).contains("isError"))
    }

    @Test("A large backup transcript travels on stdin")
    func backupTranscriptStdin() throws {
        let folder = try makeTempSupport()
        defer { try? FileManager.default.removeItem(at: folder) }
        let prompt = String(repeating: "Earlier turn\n", count: 24_000)
        let result = ProcessRunner().run(["/bin/cat"], in: folder, input: Data(prompt.utf8))
        try #require(result.status == 0, Comment(rawValue: result.err))
        let matched = result.out == prompt
        #expect(matched)
    }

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

    @Test("F3 remaining shape error after fix run sets problem and withholds malformed proposal from Apply")
    func remainingShapeErrorAfterFixWithholdsProposalAndSetsProblem() async throws {
        let support = try makeTempSupport()
        defer { try? FileManager.default.removeItem(at: support) }

        let malformedProposalReply = replyEnvelope([
            "answer": "Here is an edit for CF-12.",
            "proposals": [[
                "id": "p1",
                "kind": "editText",
                "card": "CF-12",
                "before": "Old description.",
                "after": "Updated description.",
                "why": "Clarify",
                "unknownField": "should be rejected",
            ]],
        ])

        let runner = FakeChatRunner([
            echoReply(malformedProposalReply),
            echoReply(malformedProposalReply),
        ])

        var session = ChatSession(support: support)
        let material = sampleMaterial(support: support)
        let context = ChatScreenContext(screen: "Board", project: "Storefront", card: "CF-12")

        await session.ask("Edit CF-12", context: context, material: material, run: runner)

        #expect(runner.calls.count == 2)
        #expect(session.problem?.contains("unknownField") == true)
        #expect(session.turns.count == 1)
        #expect(session.turns[0].proposals.count == 1)
        guard case .refused(let reason) = session.turns[0].proposals[0].state else {
            Issue.record("Expected malformed proposal to be withheld as .refused, got \(session.turns[0].proposals[0].state)")
            return
        }
        #expect(reason.contains("unknownField"))

        let stored = try ChatProposalStore(support: support).load()
        #expect(stored.count == 1)
        #expect(stored[0].state == session.turns[0].proposals[0].state)
    }

    @Test("F4 answer-only correction keeps unresolved refused proposal and reason on turn and in proposals.json")
    func answerOnlyFixKeepsUnresolvedRefusedProposal() async throws {
        let support = try makeTempSupport()
        defer { try? FileManager.default.removeItem(at: support) }

        let refusedFirst = replyEnvelope([
            "answer": "I will move CF-14 back to To Do.",
            "proposals": [[
                "id": "move-1",
                "kind": "move",
                "card": "CF-14",
                "before": "Building",
                "list": "To Do",
                "why": "Restart build",
            ]],
        ])
        let answerOnlyFix = replyEnvelope([
            "answer": "CF-14 is in Building so chat cannot move it.",
            "proposals": [],
        ])

        let runner = FakeChatRunner([
            echoReply(refusedFirst),
            echoReply(answerOnlyFix),
        ])

        var session = ChatSession(support: support)
        let material = sampleMaterial(
            support: support,
            cards: [
                sampleCard(id: "CF-12", list: .backlog, desc: "Old description."),
                sampleCard(id: "CF-14", title: "[Storefront] In flight", list: .building, desc: "Busy."),
            ]
        )
        let context = ChatScreenContext(screen: "Board", project: "Storefront", card: "CF-14")

        await session.ask("Move CF-14 back to To Do", context: context, material: material, run: runner)

        #expect(runner.calls.count == 2)
        #expect(session.problem == nil)
        #expect(session.turns.count == 1)
        #expect(session.turns[0].answer == "CF-14 is in Building so chat cannot move it.")
        #expect(session.turns[0].proposals.count == 1)
        #expect(session.turns[0].proposals[0].id == "move-1")
        guard case .refused(let reason) = session.turns[0].proposals[0].state else {
            Issue.record("Expected unresolved refusal to stay .refused, got \(session.turns[0].proposals[0].state)")
            return
        }
        #expect(reason.contains("Building"))

        let stored = try ChatProposalStore(support: support).load()
        #expect(stored.count == 1)
        #expect(stored[0].id == "move-1")
        #expect(stored[0].state == .refused(reason))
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

    @Test("CF-396 a reply's commands block reaches the turn whole, credential command included")
    func commandsBlockReachesTurn() async throws {
        let support = try makeTempSupport()
        defer { try? FileManager.default.removeItem(at: support) }

        let reply = replyEnvelope([
            "blocks": [
                ["type": "steps", "steps": [
                    ["text": "Save DEPLOY_TOKEN in the project's credentials", "state": "now"],
                    ["text": "Run the deploy through cherry-flow run", "state": "next"],
                ]],
                ["type": "commands", "commands": [
                    ["label": "Build", "command": "swift build"],
                    ["label": "Deploy", "command": credentialRunPrefix + "CF-12 -- ./scripts/deploy.sh --env staging"],
                ]],
            ],
            "proposals": [],
        ])
        var session = ChatSession(support: support)
        await session.ask("How do I deploy?", context: ChatScreenContext(screen: "Board", project: "Storefront", card: "CF-12"),
                          material: sampleMaterial(support: support), decisions: [], run: FakeChatRunner([echoReply(reply)]))

        #expect(session.problem == nil)
        let blocks = try #require(session.turns.last?.blocks)
        #expect(blocks.count == 2)
        guard case .commands(let commands) = blocks[1] else { Issue.record("no commands block"); return }
        #expect(commands.map(\.command) == ["swift build", credentialRunPrefix + "CF-12 -- ./scripts/deploy.sh --env staging"])
        #expect(copyAllText(commands) == "swift build\n" + credentialRunPrefix + "CF-12 -- ./scripts/deploy.sh --env staging")
    }

    @Test("CF-396 a command with a secret's value is withheld and asked to be fixed once")
    func secretCommandIsFixed() async throws {
        let support = try makeTempSupport()
        defer { try? FileManager.default.removeItem(at: support) }
        let leaky = replyEnvelope(["blocks": [["type": "commands", "commands": [["label": "Deploy", "command": "DEPLOY_TOKEN=tok-123 ./scripts/deploy.sh"]]]], "proposals": []])
        let fixed = replyEnvelope(["blocks": [["type": "commands", "commands": [["label": "Deploy", "command": credentialRunPrefix + "CF-12 -- ./scripts/deploy.sh"]]]], "proposals": []])
        let runner = FakeChatRunner([echoReply(leaky), echoReply(fixed)])
        var session = ChatSession(support: support)
        await session.ask("How do I deploy?", context: ChatScreenContext(screen: "Board", project: "Storefront", card: "CF-12"),
                          material: sampleMaterial(support: support), decisions: [], run: runner)
        #expect(session.problem == nil)
        #expect(session.turns.last?.blocks == [.commands([CopyCommand("Deploy", credentialRunPrefix + "CF-12 -- ./scripts/deploy.sh")])])
        #expect(!(session.turns.last?.blocks?.flatMap(\.texts).joined().contains("tok-123") ?? true))
    }

    @Test("CF-396 a reply that reads a credential a card declares, outside the wrapper, is asked to be fixed once")
    func declaredCredentialNeedsWrapper() async throws {
        let support = try makeTempSupport()
        defer { try? FileManager.default.removeItem(at: support) }
        let card = ChatCard(id: "CF-12", title: "[Storefront] Deploy the shop", list: .building, desc: "Repo: acme/storefront\nNeeds access: DEPLOY_KEY\n")
        let bare = replyEnvelope(["blocks": [["type": "commands", "commands": [["label": "Deploy", "command": #"curl -H "Authorization: Bearer $DEPLOY_KEY" https://api.example.test"#]]]], "proposals": []])
        let wrapped = credentialRunPrefix + #"CF-12 -- sh -c 'printf "Authorization: Bearer %s" "$DEPLOY_KEY" | curl -H @- https://api.example.test'"#
        let fixed = replyEnvelope(["blocks": [["type": "commands", "commands": [["label": "Deploy", "command": wrapped]]]], "proposals": []])
        let runner = FakeChatRunner([echoReply(bare), echoReply(fixed)])
        var session = ChatSession(support: support)
        await session.ask("How do I deploy?", context: ChatScreenContext(screen: "Board", project: "Storefront", card: "CF-12"),
                          material: sampleMaterial(support: support, cards: [card]), decisions: [], run: runner)
        #expect(session.problem == nil)
        #expect(runner.calls.count >= 2)
        #expect(session.turns.last?.blocks == [.commands([CopyCommand("Deploy", wrapped)])])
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
            .stale("Card changed.", fresh: nil),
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

        try store.clear()
        #expect(!FileManager.default.fileExists(atPath: store.fileURL.path))
        #expect(try store.load().isEmpty)

        // Calling clear again when the file is already absent is a no-op.
        try store.clear()
        #expect(!FileManager.default.fileExists(atPath: store.fileURL.path))
    }

    @Test("F2 save failure keeps unstored proposals out of turns and resumes the established session on the next ask")
    func proposalSaveFailureKeepsEstablishedSessionAndExcludesUnstoredTurn() async throws {
        let support = try makeTempSupport()
        defer { try? FileManager.default.removeItem(at: support) }

        let blockingDir = ChatProposalStore(support: support).fileURL
        let reply1 = replyEnvelope([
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
        let reply2 = replyEnvelope([
            "answer": "Second turn saved cleanly.",
            "proposals": [],
        ])

        // On turn 1, Claude succeeds, then a blocking directory at proposals.json causes save to fail.
        let runner = FakeChatRunner([
            { args, _ in
                try? FileManager.default.createDirectory(at: blockingDir, withIntermediateDirectories: true)
                let sid = sessionFlagValue(args) ?? "missing"
                return CommandResult(status: 0, out: claudeJSON(sessionID: sid, result: reply1), err: "")
            },
            echoReply(reply2),
        ])

        var session = ChatSession(support: support)
        let material = sampleMaterial(support: support)
        let context = ChatScreenContext(screen: "Board", project: "Storefront", card: "CF-12")

        await session.ask("Edit CF-12", context: context, material: material, run: runner)

        #expect(session.problem != nil)
        #expect(session.turns.isEmpty)
        #expect(!session.working)
        let establishedID = try #require(session.id)
        #expect(flagValue(runner.calls[0].args, "--session-id") == establishedID)

        // Remove the blocker; the next question must resume the established Claude session rather than starting a new one.
        try FileManager.default.removeItem(at: blockingDir)
        await session.ask("Try again", context: context, material: material, run: runner)

        #expect(session.problem == nil)
        #expect(session.id == establishedID)
        #expect(session.turns.count == 1)
        #expect(session.turns[0].answer == "Second turn saved cleanly.")
        #expect(flagValue(runner.calls[1].args, "--resume") == establishedID)
        #expect(flagValue(runner.calls[1].args, "--session-id") == nil)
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

    @Test("F1 mismatching session_id in CLI response reports problem and never switches sessions")
    func mismatchingSessionIDReportsProblemWithoutSwitching() async throws {
        let support = try makeTempSupport()
        defer { try? FileManager.default.removeItem(at: support) }

        let okReply = replyEnvelope(["answer": "Good turn.", "proposals": []])
        let rogueReply = replyEnvelope(["answer": "Wrong session.", "proposals": []])

        // 1) Turn 1 receives a different session_id ("rogue-Y"): rejected, id not switched.
        let runner1 = FakeChatRunner([
            { _, _ in CommandResult(status: 0, out: claudeJSON(sessionID: "rogue-Y", result: rogueReply), err: "") },
            echoReply(okReply),
        ])
        var session1 = ChatSession(id: "session-X", support: support)
        let material = sampleMaterial(support: support)
        let context = ChatScreenContext(screen: "Board", project: "Storefront", card: "CF-12")

        await session1.ask("Turn 1", context: context, material: material, run: runner1)
        #expect(session1.problem?.contains("rogue-Y") == true)
        #expect(session1.problem?.contains("session-X") == true)
        #expect(session1.turns.isEmpty)
        #expect(session1.id == "session-X")

        // Next call still uses --session-id session-X, never --resume rogue-Y.
        await session1.ask("Retry Turn 1", context: context, material: material, run: runner1)
        #expect(session1.problem == nil)
        #expect(session1.id == "session-X")
        #expect(flagValue(runner1.calls[1].args, "--session-id") == "session-X")
        #expect(flagValue(runner1.calls[1].args, "--resume") == nil)

        // 2) On Turn 2 (resume), a response with "rogue-Z" reports problem and keeps session-X for Turn 3.
        let runner2 = FakeChatRunner([
            { _, _ in CommandResult(status: 0, out: claudeJSON(sessionID: "rogue-Z", result: rogueReply), err: "") },
            echoReply(okReply),
        ])
        let turnsBeforeMismatch = session1.turns
        await session1.ask("Turn 2 mismatch", context: context, material: material, run: runner2)
        #expect(session1.problem?.contains("rogue-Z") == true)
        #expect(session1.turns == turnsBeforeMismatch)
        #expect(session1.id == "session-X")

        await session1.ask("Turn 3", context: context, material: material, run: runner2)
        #expect(session1.problem == nil)
        #expect(session1.id == "session-X")
        #expect(flagValue(runner2.calls[1].args, "--resume") == "session-X")
    }

    @Test("F5 fresh session using the same support directory cannot load prior session proposals")
    func freshSessionInvalidatesAndDiscardsPriorProposals() async throws {
        let support = try makeTempSupport()
        defer { try? FileManager.default.removeItem(at: support) }

        let reply = replyEnvelope([
            "answer": "Proposed a comment.",
            "proposals": [[
                "id": "old-p1",
                "kind": "comment",
                "card": "CF-12",
                "after": "From previous session.",
                "why": "Previous session",
            ]],
        ])
        let runner = FakeChatRunner([echoReply(reply)])
        let material = sampleMaterial(support: support)
        let context = ChatScreenContext(screen: "Board", project: "Storefront", card: "CF-12")

        var previous = ChatSession(support: support)
        await previous.ask("Turn 1", context: context, material: material, run: runner)
        #expect(try ChatProposalStore(support: support).load().count == 1)

        // Opening a fresh session with the same support directory immediately discards old proposals.
        let freshWithSupport = ChatSession(support: support)
        #expect(freshWithSupport.problem == nil)
        #expect(!FileManager.default.fileExists(atPath: ChatProposalStore(support: support).fileURL.path))
        #expect(try (freshWithSupport.store?.load() ?? []).isEmpty)
        #expect(try ChatProposalStore(support: support).load().isEmpty)

        // Also when a fresh session is created without support and its first ask fails, old proposals are discarded first.
        try ChatProposalStore(support: support).save(previous.turns[0].proposals)
        #expect(try ChatProposalStore(support: support).load().count == 1)

        var freshWithoutSupport = ChatSession()
        let failingRunner = FakeChatRunner([{ _, _ in CommandResult(status: 1, out: "", err: "offline") }])
        await freshWithoutSupport.ask("Will fail", context: context, material: material, run: failingRunner)
        #expect(freshWithoutSupport.problem == "offline")
        #expect(!FileManager.default.fileExists(atPath: ChatProposalStore(support: support).fileURL.path))
        #expect(try ChatProposalStore(support: support).load().isEmpty)
    }

    @Test("F6 nonwritable chat directory surfaces clear error, hides old proposals, and succeeds on retry")
    func nonwritableChatDirectorySurfacesClearFailureAndAllowsRetry() async throws {
        let support = try makeTempSupport()
        let chatDir = support.appendingPathComponent("chat", isDirectory: true)
        let proposalsURL = ChatProposalStore(support: support).fileURL
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: chatDir.path)
            try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: proposalsURL.path)
            try? FileManager.default.removeItem(at: support)
        }

        let reply = replyEnvelope([
            "answer": "Proposed edit.",
            "proposals": [[
                "id": "p1",
                "kind": "comment",
                "card": "CF-12",
                "after": "Stale proposal from old chat.",
                "why": "Old chat",
            ]],
        ])
        let runner = FakeChatRunner([echoReply(reply)])
        let material = sampleMaterial(support: support)
        let context = ChatScreenContext(screen: "Board", project: "Storefront", card: "CF-12")

        var session = ChatSession(support: support)
        await session.ask("Turn 1", context: context, material: material, run: runner)
        #expect(FileManager.default.fileExists(atPath: proposalsURL.path))

        // Lock permissions on both the file and chat directory so unlink AND in-place write fail.
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: proposalsURL.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: chatDir.path)

        // Direct store.clear() must throw instead of swallowing deletion failure.
        #expect(throws: Error.self) {
            try ChatProposalStore(support: support).clear()
        }

        // newChat() resets conversation, surfaces deletion failure, and hides old proposals from the new conversation.
        session.newChat()
        #expect(session.id == nil)
        #expect(session.turns.isEmpty)
        #expect(session.problem != nil)
        #expect(try (session.store?.load() ?? []).isEmpty)

        // Restore write permissions and retry newChat(): deletion now succeeds and problem clears.
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: chatDir.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: proposalsURL.path)

        session.newChat()
        #expect(session.problem == nil)
        #expect(!FileManager.default.fileExists(atPath: proposalsURL.path))
        #expect(try ChatProposalStore(support: support).load().isEmpty)
    }

    @Test("F4 dropping a refused move that shifts an unrelated comment to p1 still keeps the refused move")
    func positionalIDShiftDoesNotDropUnresolvedRefusal() async throws {
        let support = try makeTempSupport()
        defer { try? FileManager.default.removeItem(at: support) }

        // Both proposals omit "id", so parser assigns p1 to the refused move and p2 to the valid comment.
        let firstReply = replyEnvelope([
            "answer": "Move CF-14 and comment on CF-12.",
            "proposals": [
                [
                    "kind": "move",
                    "card": "CF-14",
                    "before": "Building",
                    "list": "To Do",
                    "why": "Restart build",
                ],
                [
                    "kind": "comment",
                    "card": "CF-12",
                    "after": "Checked test data.",
                    "why": "Record note",
                ],
            ],
        ])

        // Fix reply drops the refused move, so the unrelated comment shifts to p1.
        let fixReply = replyEnvelope([
            "answer": "Cannot move CF-14 while Building; keeping the comment on CF-12.",
            "proposals": [
                [
                    "kind": "comment",
                    "card": "CF-12",
                    "after": "Checked test data.",
                    "why": "Record note",
                ],
            ],
        ])

        let runner = FakeChatRunner([
            echoReply(firstReply),
            echoReply(fixReply),
        ])

        var session = ChatSession(support: support)
        let material = sampleMaterial(
            support: support,
            cards: [
                sampleCard(id: "CF-12", list: .backlog, desc: "Old description."),
                sampleCard(id: "CF-14", title: "[Storefront] In flight", list: .building, desc: "Busy."),
            ]
        )
        let context = ChatScreenContext(screen: "Board", project: "Storefront", card: "CF-14")

        await session.ask("Move CF-14 and comment on CF-12", context: context, material: material, run: runner)

        #expect(runner.calls.count == 2)
        #expect(session.problem == nil)
        #expect(session.turns.count == 1)

        let items = session.turns[0].proposals
        #expect(items.count == 2)
        #expect(Set(items.map(\.id)).count == 2)
        #expect(items.contains { $0.proposal.kind == .comment && $0.proposal.card == "CF-12" && $0.state == .ready })
        let refusedMove = try #require(items.first { $0.proposal.kind == .move && $0.proposal.card == "CF-14" })
        guard case .refused(let reason) = refusedMove.state else {
            Issue.record("Expected refused move to stay .refused, got \(refusedMove.state)")
            return
        }
        #expect(reason.contains("Building"))

        let stored = try ChatProposalStore(support: support).load()
        #expect(stored == items)
    }

    @Test("F4 ambiguous refusals on the same kind and target without explicit IDs are kept")
    func ambiguousPositionalRefusalsAreKept() async throws {
        let support = try makeTempSupport()
        defer { try? FileManager.default.removeItem(at: support) }

        let firstReply = replyEnvelope([
            "answer": "Trying two moves on CF-12.",
            "proposals": [
                ["kind": "move", "card": "CF-12", "before": "Backlog", "list": "Done", "why": "First attempt"],
                ["kind": "move", "card": "CF-12", "before": "Backlog", "list": "Verifying", "why": "Second attempt"],
            ],
        ])
        let fixReply = replyEnvelope([
            "answer": "Moving CF-12 to Discarded instead.",
            "proposals": [
                ["kind": "move", "card": "CF-12", "before": "Backlog", "list": "Discarded", "why": "Valid move"],
            ],
        ])

        let runner = FakeChatRunner([echoReply(firstReply), echoReply(fixReply)])
        var session = ChatSession(support: support)
        let material = sampleMaterial(support: support)
        let context = ChatScreenContext(screen: "Board", project: "Storefront", card: "CF-12")

        await session.ask("Move CF-12", context: context, material: material, run: runner)

        let items = session.turns[0].proposals
        let refusedCount = items.filter { if case .refused = $0.state { true } else { false } }.count
        #expect(items.contains { $0.state == .ready && $0.proposal.list == .discarded })
        #expect(refusedCount == 2)
        #expect(Set(items.map(\.id)).count == items.count)
        #expect(try ChatProposalStore(support: support).load() == items)
    }

    @Test("F6 non-searchable chat directory (0000) surfaces clear error and succeeds on retry after permissions return")
    func nonSearchableChatDirectorySurfacesClearFailureAndRetries() async throws {
        let support = try makeTempSupport()
        let chatDir = support.appendingPathComponent("chat", isDirectory: true)
        let proposalsURL = ChatProposalStore(support: support).fileURL
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: chatDir.path)
            try? FileManager.default.removeItem(at: support)
        }

        let reply = replyEnvelope([
            "answer": "Proposed edit.",
            "proposals": [[
                "id": "p1",
                "kind": "comment",
                "card": "CF-12",
                "after": "Pending comment.",
                "why": "Keep track",
            ]],
        ])
        let runner = FakeChatRunner([echoReply(reply)])
        let material = sampleMaterial(support: support)
        let context = ChatScreenContext(screen: "Board", project: "Storefront", card: "CF-12")

        var session = ChatSession(support: support)
        await session.ask("Turn 1", context: context, material: material, run: runner)
        let oldSessionID = try #require(session.id)
        let oldSessionDir = ChatSession.sessionFolder(support: support, session: oldSessionID)
        #expect(FileManager.default.fileExists(atPath: proposalsURL.path))
        #expect(FileManager.default.fileExists(atPath: oldSessionDir.path))

        // Remove search (+x) permission so FileManager.fileExists returns false for children.
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: chatDir.path)

        #expect(throws: Error.self) {
            try ChatProposalStore(support: support).clear()
        }

        session.newChat()
        #expect(session.id == nil)
        #expect(session.turns.isEmpty)
        #expect(session.problem != nil)

        // Restore permissions: proposals.json is still on disk until retry, yet unavailable to the new conversation.
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: chatDir.path)
        #expect(FileManager.default.fileExists(atPath: proposalsURL.path))
        #expect(try (session.store?.load() ?? []).isEmpty)

        // Retrying newChat() now removes proposals.json and the old session folder, and clears problem.
        session.newChat()
        #expect(session.problem == nil)
        #expect(!FileManager.default.fileExists(atPath: proposalsURL.path))
        #expect(!FileManager.default.fileExists(atPath: oldSessionDir.path))
    }

    @Test("F8 create proposal fixed with [Storefront] prefix and explicit ID resolves refusal without duplicate")
    func createPrefixFixWithExplicitIDResolvesRefusal() async throws {
        let support = try makeTempSupport()
        defer { try? FileManager.default.removeItem(at: support) }

        let refusedFirst = replyEnvelope([
            "answer": "Creating a backlog card for gift wrap.",
            "proposals": [[
                "id": "create-1",
                "kind": "create",
                "list": "Backlog",
                "title": "Add gift wrap",
                "after": "Repo: acme/storefront\nDepends on: none\n\nSupport gift wrap at checkout.",
                "why": "Customer request",
            ]],
        ])
        let fixedSecond = replyEnvelope([
            "answer": "Added the [Storefront] prefix to the new card.",
            "proposals": [[
                "id": "create-1",
                "kind": "create",
                "list": "Backlog",
                "title": "[Storefront] Add gift wrap option",
                "after": "Repo: acme/storefront\nDepends on: none\n\nSupport gift wrap at checkout.",
                "why": "Customer request",
            ]],
        ])

        let runner = FakeChatRunner([echoReply(refusedFirst), echoReply(fixedSecond)])
        var session = ChatSession(support: support)
        let material = sampleMaterial(support: support)
        let context = ChatScreenContext(screen: "Board", project: "Storefront")

        await session.ask("Create a gift wrap card", context: context, material: material, run: runner)

        #expect(runner.calls.count == 2)
        #expect(session.problem == nil)
        #expect(session.turns.count == 1)

        let items = session.turns[0].proposals
        #expect(items.count == 1)
        #expect(items[0].id == "create-1")
        #expect(items[0].state == .ready)
        #expect(items[0].proposal.title == "[Storefront] Add gift wrap option")
        #expect(try ChatProposalStore(support: support).load() == items)
    }

    @Test("F8 create proposal fixed with [Storefront] prefix and omitted ID resolves match while keeping unrelated create refusal")
    func createPrefixFixWithOmittedIDResolvesMatchAndKeepsUnmatchedCreateRefusal() async throws {
        let support = try makeTempSupport()
        defer { try? FileManager.default.removeItem(at: support) }

        let refusedFirst = replyEnvelope([
            "answer": "Creating two new cards.",
            "proposals": [
                [
                    "kind": "create",
                    "list": "Backlog",
                    "title": "  Add   gift wrap  ",
                    "after": "Repo: acme/storefront\nDepends on: none\n\nSupport gift wrap at checkout.",
                    "why": "Customer request",
                ],
                [
                    "kind": "create",
                    "list": "Done",
                    "title": "[Storefront] Already finished card",
                    "after": "Cannot create directly in Done.",
                    "why": "Wrong destination",
                ],
            ],
        ])
        let fixedSecond = replyEnvelope([
            "answer": "Fixed the gift wrap title and dropped the Done card.",
            "proposals": [
                [
                    "kind": "create",
                    "list": "Backlog",
                    "title": "[Storefront] Add gift wrap",
                    "after": "Repo: acme/storefront\nDepends on: none\n\nSupport gift wrap at checkout.",
                    "why": "Customer request",
                ],
            ],
        ])

        let runner = FakeChatRunner([echoReply(refusedFirst), echoReply(fixedSecond)])
        var session = ChatSession(support: support)
        let material = sampleMaterial(support: support)
        let context = ChatScreenContext(screen: "Board", project: "Storefront")

        await session.ask("Create two cards", context: context, material: material, run: runner)

        #expect(runner.calls.count == 2)
        #expect(session.problem == nil)
        #expect(session.turns.count == 1)

        let items = session.turns[0].proposals
        #expect(items.count == 2)
        #expect(Set(items.map(\.id)).count == 2)

        let readyItems = items.filter { $0.state == .ready }
        #expect(readyItems.count == 1)
        #expect(readyItems[0].proposal.title == "[Storefront] Add gift wrap")

        let refusedItems = items.filter { if case .refused = $0.state { true } else { false } }
        #expect(refusedItems.count == 1)
        #expect(refusedItems[0].proposal.title == "[Storefront] Already finished card")
        #expect(try ChatProposalStore(support: support).load() == items)
    }

    @Test("F7 two unchanged ID-less refused moves on the same card stay two refusals, not four")
    func twoUnchangedIDLessRefusedMovesAreNotDuplicated() async throws {
        let support = try makeTempSupport()
        defer { try? FileManager.default.removeItem(at: support) }

        let repeatedRefusals = replyEnvelope([
            "answer": "Trying two moves on CF-12.",
            "proposals": [
                ["kind": "move", "card": "CF-12", "before": "Backlog", "list": "Done", "why": "First attempt"],
                ["kind": "move", "card": "CF-12", "before": "Backlog", "list": "Verifying", "why": "Second attempt"],
            ],
        ])

        let runner = FakeChatRunner([echoReply(repeatedRefusals), echoReply(repeatedRefusals)])
        var session = ChatSession(support: support)
        let material = sampleMaterial(support: support)
        let context = ChatScreenContext(screen: "Board", project: "Storefront", card: "CF-12")

        await session.ask("Move CF-12", context: context, material: material, run: runner)

        #expect(runner.calls.count == 2)
        #expect(session.problem == nil)
        #expect(session.turns.count == 1)

        let items = session.turns[0].proposals
        #expect(items.count == 2)
        #expect(items.allSatisfy { if case .refused = $0.state { true } else { false } })
        #expect(items.map(\.proposal.list) == [.done, .verifying])
        #expect(try ChatProposalStore(support: support).load() == items)
    }

    @Test("CF-501 asking for missing repo/dependencies returns no proposal, and a Backlog create missing them triggers fix warning not to assume none")
    func createMissingRepoAndDependenciesFlow() async throws {
        // Part 1: agent asks the user for repository and dependencies before proposing creation.
        do {
            let support = try makeTempSupport()
            defer { try? FileManager.default.removeItem(at: support) }

            let askUser = replyEnvelope([
                "answer": "Qual repositório esse card deve usar e ele depende de algum card existente?",
                "proposals": [],
            ])
            let runner = FakeChatRunner([echoReply(askUser)])
            var session = ChatSession(support: support)
            let material = sampleMaterial(support: support)
            let context = ChatScreenContext(screen: "Backlog", project: "Storefront")

            await session.ask("Cria um card no Backlog para gift wrap", context: context, material: material, run: runner)

            #expect(runner.calls.count == 1)
            #expect(session.problem == nil)
            #expect(session.turns.count == 1)
            #expect(session.turns[0].proposals.isEmpty)
            #expect(session.turns[0].answer?.contains("repositório") == true)
        }

        // Part 2: agent forgets Repo: and Depends on: on a Backlog create; validation refuses and fix prompt warns not to assume none.
        do {
            let support = try makeTempSupport()
            defer { try? FileManager.default.removeItem(at: support) }

            let missingMetadata = replyEnvelope([
                "answer": "Creating a Backlog card.",
                "proposals": [[
                    "id": "p1",
                    "kind": "create",
                    "list": "Backlog",
                    "title": "[Storefront] Add gift wrap",
                    "after": "Support gift wrap at checkout.",
                    "why": "Customer request",
                ]],
            ])
            let fixedWithInfo = replyEnvelope([
                "answer": "Included the repository and dependency on CF-12.",
                "proposals": [[
                    "id": "p1",
                    "kind": "create",
                    "list": "Backlog",
                    "title": "[Storefront] Add gift wrap",
                    "after": "Repo: acme/storefront\nDepends on: D1 CF-12\n\nSupport gift wrap at checkout.",
                    "why": "Customer request",
                ]],
            ])

            let runner = FakeChatRunner([echoReply(missingMetadata), echoReply(fixedWithInfo)])
            var session = ChatSession(support: support)
            let material = sampleMaterial(support: support)
            let context = ChatScreenContext(screen: "Backlog", project: "Storefront")

            await session.ask("Create a Backlog card in acme/storefront depending on CF-12", context: context, material: material, run: runner)

            #expect(runner.calls.count == 2)
            let repairPrompt = runner.calls[1].args.last ?? ""
            #expect(repairPrompt.contains("Repo:"))
            #expect(repairPrompt.contains("Depends on:"))
            #expect(repairPrompt.contains("Use the conversation and project context"))
            #expect(repairPrompt.contains("drop the create proposal and ask the user for clarification instead."))
            #expect(session.problem == nil)
            #expect(session.turns.count == 1)
            #expect(session.turns[0].proposals.count == 1)
            #expect(session.turns[0].proposals[0].state == .ready)
            #expect(session.turns[0].proposals[0].proposal.list == .backlog)
        }
    }

    @Test("CF-501 F4 repair asking for missing metadata with proposals: [] withdraws incomplete creates (Backlog, To Do, bad title, omitted list) while keeping unrelated refusals")
    func incompleteCreateWithdrawnOnClarificationAndOthersPreserved() async throws {
        // Backlog, To Do, invalid title, and omitted list: all missing Repo:/Depends on: -> withdrawn when repair asks with proposals: [].
        let incompleteCases: [(label: String, proposal: [String: Any])] = [
            ("Backlog", [
                "id": "p1",
                "kind": "create",
                "list": "Backlog",
                "title": "[Storefront] Add gift wrap",
                "after": "Support gift wrap at checkout.",
                "why": "Customer request",
            ]),
            ("To Do", [
                "id": "p1",
                "kind": "create",
                "list": "To Do",
                "title": "[Storefront] Add gift wrap",
                "after": "## Acceptance criteria\n- tests pass",
                "why": "Customer request",
            ]),
            ("Invalid title + missing metadata", [
                "id": "p1",
                "kind": "create",
                "list": "Backlog",
                "title": "Add gift wrap",
                "after": "Missing repo and dependencies.",
                "why": "Customer request",
            ]),
            ("Omitted list + missing metadata", [
                "id": "p1",
                "kind": "create",
                "title": "[Storefront] Add gift wrap",
                "after": "Missing list, repo, and dependencies.",
                "why": "Customer request",
            ]),
        ]

        for (label, proposal) in incompleteCases {
            let support = try makeTempSupport()
            defer { try? FileManager.default.removeItem(at: support) }

            let incompleteFirst = replyEnvelope([
                "answer": "Proposing card.",
                "proposals": [proposal],
            ])
            let askForMissing = replyEnvelope([
                "answer": "Qual repositório (owner/repo) e de quais cards ele depende?",
                "proposals": [],
            ])

            let runner = FakeChatRunner([echoReply(incompleteFirst), echoReply(askForMissing)])
            var session = ChatSession(support: support)
            let material = sampleMaterial(support: support)
            let context = ChatScreenContext(screen: "Backlog", project: "Storefront")

            await session.ask("Cria um card para gift wrap (\(label))", context: context, material: material, run: runner)

            #expect(runner.calls.count == 2)
            let repairPrompt = runner.calls[1].args.last ?? ""
            #expect(repairPrompt.contains("Repo:"))
            #expect(repairPrompt.contains("Depends on:"))
            #expect(repairPrompt.contains("Use the conversation and project context"))
            #expect(repairPrompt.contains("drop the create proposal and ask the user for clarification instead."))
            #expect(session.problem == nil)
            #expect(session.turns.count == 1)
            #expect(session.turns[0].proposals.isEmpty)
            #expect(session.turns[0].answer?.contains("repositório") == true)
            #expect(try ChatProposalStore(support: support).load().isEmpty)
        }

        // Preservation check: withdrawing an incomplete create still keeps non-create refusals AND creates that already have valid Repo:/Depends on:.
        do {
            let support = try makeTempSupport()
            defer { try? FileManager.default.removeItem(at: support) }

            let mixedFirst = replyEnvelope([
                "answer": "Proposing changes.",
                "proposals": [
                    [
                        "id": "p1",
                        "kind": "create",
                        "list": "Backlog",
                        "title": "[Storefront] Missing metadata",
                        "after": "No repo or deps.",
                        "why": "Incomplete",
                    ],
                    [
                        "id": "p2",
                        "kind": "create",
                        "list": "Backlog",
                        "title": "Valid metadata bad title",
                        "after": "Repo: acme/storefront\nDepends on: none\n\nComplete metadata.",
                        "why": "Only title is wrong",
                    ],
                    [
                        "id": "p3",
                        "kind": "move",
                        "card": "CF-12",
                        "before": "Backlog",
                        "list": "Done",
                        "why": "Illegal move",
                    ],
                ],
            ])
            let clarifyOnly = replyEnvelope([
                "answer": "Informe o repositório e as dependências para o card incompleto.",
                "proposals": [],
            ])

            let runner = FakeChatRunner([echoReply(mixedFirst), echoReply(clarifyOnly)])
            var session = ChatSession(support: support)
            let material = sampleMaterial(support: support)
            let context = ChatScreenContext(screen: "Board", project: "Storefront")

            await session.ask("Create cards and move CF-12", context: context, material: material, run: runner)

            #expect(runner.calls.count == 2)
            #expect(session.turns.count == 1)
            let remaining = session.turns[0].proposals
            #expect(remaining.count == 2)
            #expect(remaining.map(\.id) == ["p2", "p3"])
            #expect(remaining.allSatisfy { if case .refused = $0.state { true } else { false } })
        }
    }

    @Test("CF-501 F4 repair asking for missing metadata with proposals: [] and extra top-level why field withdraws incomplete creates and preserves format warning")
    func incompleteCreateWithdrawnWhenClarificationHasExtraTopLevelField() async throws {
        let incompleteCases: [(label: String, proposal: [String: Any])] = [
            ("Backlog", [
                "id": "p1",
                "kind": "create",
                "list": "Backlog",
                "title": "[Storefront] Add gift wrap",
                "after": "Support gift wrap at checkout.",
                "why": "Customer request",
            ]),
            ("To Do", [
                "id": "p1",
                "kind": "create",
                "list": "To Do",
                "title": "[Storefront] Add gift wrap",
                "after": "## Acceptance criteria\n- tests pass",
                "why": "Customer request",
            ]),
        ]

        for (label, proposal) in incompleteCases {
            let support = try makeTempSupport()
            defer { try? FileManager.default.removeItem(at: support) }

            let incompleteFirst = replyEnvelope([
                "answer": "Proposing card.",
                "proposals": [proposal],
            ])
            let askWithExtraWhy = replyEnvelope([
                "answer": "Qual repositório (owner/repo) e de quais cards ele depende?",
                "why": "Preciso desses dados antes de propor o card.",
                "proposals": [],
            ])

            let runner = FakeChatRunner([echoReply(incompleteFirst), echoReply(askWithExtraWhy)])
            var session = ChatSession(support: support)
            let material = sampleMaterial(support: support)
            let context = ChatScreenContext(screen: "Board", project: "Storefront")

            await session.ask("Cria um card para gift wrap (\(label))", context: context, material: material, run: runner)

            #expect(runner.calls.count == 2)
            #expect(session.turns.count == 1)
            #expect(session.turns[0].answer?.contains("repositório") == true)
            #expect(session.turns[0].proposals.isEmpty)
            #expect(try ChatProposalStore(support: support).load().isEmpty)
            #expect(session.problem?.contains("\"why\"") == true)
            #expect(session.turns[0].problem?.contains("\"why\"") == true)
        }

        // If `proposals` itself failed shape parsing (so `proposals` ended up empty only because a broken
        // proposal was dropped), keep the original refused proposal and surface the format warning.
        do {
            let support = try makeTempSupport()
            defer { try? FileManager.default.removeItem(at: support) }

            let incompleteFirst = replyEnvelope([
                "answer": "Proposing card.",
                "proposals": [[
                    "id": "p1",
                    "kind": "create",
                    "list": "Backlog",
                    "title": "[Storefront] Add gift wrap",
                    "after": "Support gift wrap at checkout.",
                    "why": "Customer request",
                ]],
            ])
            let malformedProposalsFix = replyEnvelope([
                "answer": "Updated proposal.",
                "proposals": [[
                    "id": "p1",
                    "kind": "create",
                    "list": "NotAList",
                    "title": "[Storefront] Add gift wrap",
                    "after": "Repo: acme/storefront\nDepends on: none",
                    "why": "Customer request",
                ]],
            ])

            let runner = FakeChatRunner([echoReply(incompleteFirst), echoReply(malformedProposalsFix)])
            var session = ChatSession(support: support)
            let material = sampleMaterial(support: support)
            let context = ChatScreenContext(screen: "Board", project: "Storefront")

            await session.ask("Cria um card para gift wrap", context: context, material: material, run: runner)

            #expect(runner.calls.count == 2)
            #expect(session.turns.count == 1)
            #expect(session.turns[0].proposals.count == 1)
            #expect(session.problem?.contains("NotAList") == true)
        }
    }

    @Test("CF-501 F5 real chat session preserves imported card shortLink aliases for Backlog create dependencies")
    func backlogCreateWithImportedCardShortLinkPassesThroughSession() async throws {
        let support = try makeTempSupport()
        defer { try? FileManager.default.removeItem(at: support) }

        let imported = TaskItem(
            id: "CF-10",
            shortLink: "Aaaa1111",
            url: URL(string: "https://trello.com/c/Aaaa1111")!,
            project: "Storefront",
            title: "Imported base card",
            list: .toDo,
            status: "To Do",
            running: false,
            repo: "acme/storefront",
            name: "[Storefront] Imported base card"
        )
        let material = chatMaterial(
            project: "Storefront",
            projectRepos: ["acme/storefront"],
            tasks: [imported],
            descs: ["CF-10": "Repo: acme/storefront\nDepends on: none\n\n## Acceptance criteria\n- tests pass"],
            comments: [:],
            repoFolders: [:],
            history: [:],
            vault: nil,
            claude: URL(fileURLWithPath: "/usr/local/bin/claude"),
            support: support,
            selected: nil
        )
        #expect(material.cards.first?.shortLink == "Aaaa1111")

        let reply = replyEnvelope([
            "answer": "Proposed Backlog card depending on imported card Aaaa1111.",
            "proposals": [[
                "id": "p1",
                "kind": "create",
                "list": "Backlog",
                "title": "[Storefront] Follow-up on imported card",
                "after": "Repo: acme/storefront\nDepends on: D1 Aaaa1111\n\nFollow-up work.",
                "why": "Depends on imported card.",
            ]],
        ])

        var session = ChatSession(support: support)
        let context = ChatScreenContext(screen: "Backlog", project: "Storefront")
        await session.ask(
            "Cria um card no Backlog no repo acme/storefront dependendo de Aaaa1111",
            context: context,
            material: material,
            run: FakeChatRunner([echoReply(reply)])
        )

        #expect(session.problem == nil)
        #expect(session.turns.count == 1)
        #expect(session.turns[0].proposals.count == 1)
        #expect(session.turns[0].proposals[0].state == .ready)
        #expect(session.turns[0].proposals[0].proposal.list == .backlog)
    }

    @Test("CF-507 session sends project repositories in prompt and accepts inferred create proposal with metadata for review")
    func sessionInferredCreateProposalExposesMetadataForReview() async throws {
        let support = try makeTempSupport()
        defer { try? FileManager.default.removeItem(at: support) }

        let base = ChatCard(
            id: "CF-10",
            title: "[Storefront] Add checkout API",
            list: .building,
            repo: "acme/storefront-api",
            desc: "Repo: acme/storefront-api\nDepends on: none\n\n## Acceptance criteria\n- endpoint works"
        )
        let material = ChatMaterial(
            project: "Storefront",
            cards: [base],
            selected: "CF-10",
            projectRepos: ["acme/storefront-api"],
            repoFolders: ["acme/storefront-api": URL(fileURLWithPath: "/w/storefront-api", isDirectory: true)],
            claude: URL(fileURLWithPath: "/usr/local/bin/claude"),
            support: support
        )
        let inferredReply = replyEnvelope([
            "answer": "Propõe o card no repositório `acme/storefront-api` dependendo de `CF-10`.",
            "proposals": [[
                "id": "p1",
                "kind": "create",
                "list": "To Do",
                "title": "[Storefront] Add checkout webhook retry",
                "after": "Repo: acme/storefront-api\nDepends on: D1 CF-10\n\nRetry failed checkout webhooks.\n\n## Acceptance criteria\n- retries with backoff",
                "why": "Identified acme/storefront-api from project context and CF-10 as prerequisite.",
            ]],
        ])

        let runner = FakeChatRunner([echoReply(inferredReply)])
        var session = ChatSession(support: support)
        let context = ChatScreenContext(screen: "Board", project: "Storefront", card: "CF-10")
        await session.ask("Cria um card em To Do para retry de webhook do checkout", context: context, material: material, run: runner)

        #expect(runner.calls.count == 1)
        let sentPrompt = runner.calls[0].args.last ?? ""
        #expect(sentPrompt.contains("- Project repositories:\n- acme/storefront-api\n"))
        #expect(session.problem == nil)
        #expect(session.turns.count == 1)
        #expect(session.turns[0].proposals.count == 1)
        let item = session.turns[0].proposals[0]
        #expect(item.state == .ready)
        #expect(
            chatCreateMetadata(for: item.proposal) == ChatCreateMetadata(
                repo: "acme/storefront-api",
                dependencies: .cards(["CF-10"])
            )
        )
    }
}

@Suite struct ChatOwnerTests {
    @Test("CF-242 F3 a turn whose conversation was replaced while it ran writes no proposals.json")
    func revokedTurnWritesNothing() async throws {
        let support = try makeTempSupport()
        defer { try? FileManager.default.removeItem(at: support) }
        let reply = replyEnvelope([
            "answer": "Proposed.",
            "proposals": [["id": "p1", "kind": "editText", "card": "CF-12", "before": "Old description.", "after": "New description.", "why": "Clearer"]],
        ])
        let owner = ChatOwner()
        let runner = FakeChatRunner([{ args, dir in
            owner.revoke() // New chat pressed while the agent was answering
            return echoReply(reply)(args, dir)
        }])
        var session = ChatSession()
        session.owner = owner
        await session.ask("Rewrite CF-12", context: ChatScreenContext(screen: "Board", project: "Storefront", card: "CF-12"),
                          material: sampleMaterial(support: support), run: runner)
        #expect(!FileManager.default.fileExists(atPath: ChatProposalStore(support: support).fileURL.path))
        #expect(session.turns.isEmpty)
        #expect(session.problem != nil)
    }

    @Test("CF-242 F3 New chat deletes proposals.json a first turn saved on a copy while the live session had no store")
    func newChatClearsFirstTurnsFile() async throws {
        let support = try makeTempSupport()
        defer { try? FileManager.default.removeItem(at: support) }
        let reply = replyEnvelope([
            "answer": "Proposed.",
            "proposals": [["id": "p1", "kind": "editText", "card": "CF-12", "before": "Old description.", "after": "New description.", "why": "Clearer"]],
        ])
        let old = ChatOwner()
        var live = ChatSession()
        live.owner = old
        #expect(live.store == nil)
        var copy = live // the app asks on a copy
        await copy.ask("Rewrite CF-12", context: ChatScreenContext(screen: "Board", project: "Storefront", card: "CF-12"),
                       material: sampleMaterial(support: support), run: FakeChatRunner([echoReply(reply)]))
        let file = ChatProposalStore(support: support).fileURL
        #expect(FileManager.default.fileExists(atPath: file.path))
        // New chat before the copy was published: revoke, new owner, give the live session the store, then start over.
        old.revoke()
        live.owner = ChatOwner()
        if live.store == nil { live.store = ChatProposalStore(support: support, owner: live.owner) }
        live.newChat()
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(live.problem == nil)
    }

    @Test("CF-242 F3 the current conversation saves and clears as before")
    func currentOwnerWrites() throws {
        let support = try makeTempSupport()
        defer { try? FileManager.default.removeItem(at: support) }
        let owner = ChatOwner()
        let store = ChatProposalStore(support: support, owner: owner)
        try store.save([])
        #expect(FileManager.default.fileExists(atPath: store.fileURL.path))
        owner.revoke()
        #expect(throws: (any Error).self) { try store.save([]) }
        #expect(throws: (any Error).self) { try store.clear() }
        #expect(FileManager.default.fileExists(atPath: store.fileURL.path))
    }
}

@Suite struct ChatPendingTurnTests {
    private let board = ChatScreenContext(screen: "Board", project: "Storefront", card: "CF-12")

    @Test("CF-272 the question shows as a pending turn at once, then the same turn gets its answer with no duplicate")
    func pendingTurnGetsItsAnswer() async throws {
        let support = try makeTempSupport()
        defer { try? FileManager.default.removeItem(at: support) }
        let reply = replyEnvelope([
            "answer": "CF-12 waits on test data.",
            "proposals": [["id": "p1", "kind": "comment", "card": "CF-12", "after": "Noted.", "why": "Record it"]],
        ])
        var live = ChatSession(support: support)
        let id = live.begin("Why is CF-12 stuck?", context: board)
        // While the agent answers, the question is already in the chat and the panel shows it working.
        #expect(live.turns.count == 1)
        #expect(live.turns[0].id == id)
        #expect(live.turns[0].question == "Why is CF-12 stuck?")
        #expect(live.turns[0].pending)
        #expect(live.turns[0].answer == nil)
        #expect(live.working)
        #expect(live.pendingTurn?.id == id)

        var copy = live // the app asks on a copy
        let outcome = await copy.ask("Why is CF-12 stuck?", context: board, material: sampleMaterial(support: support), run: FakeChatRunner([echoReply(reply)]))
        #expect(outcome == .answered)
        #expect(copy.turns.count == 1)
        #expect(copy.turns[0].id == id)
        #expect(!copy.turns[0].pending)
        #expect(copy.turns[0].answer == "CF-12 waits on test data.")
        #expect(copy.turns[0].proposals.map(\.id) == ["p1"])
        #expect(copy.turns[0].problem == nil)
        #expect(copy.pendingTurn == nil)
        #expect(!copy.working)
        // The saved proposals file still holds the turn's proposals.
        #expect(try ChatProposalStore(support: support).load().map(\.id) == ["p1"])
    }

    @Test("CF-272 ask without begin still adds one answered turn")
    func askWithoutBegin() async throws {
        let support = try makeTempSupport()
        defer { try? FileManager.default.removeItem(at: support) }
        let reply = replyEnvelope(["answer": "Fine.", "proposals": []])
        var session = ChatSession(support: support)
        await session.ask("Hello", context: board, material: sampleMaterial(support: support), run: FakeChatRunner([echoReply(reply), echoReply(reply)]))
        await session.ask("Again", context: board, material: sampleMaterial(support: support), run: FakeChatRunner([echoReply(reply)]))
        #expect(session.turns.map(\.question) == ["Hello", "Again"])
        #expect(session.turns.allSatisfy { !$0.pending })
    }

    @Test("CF-272 a failed turn is not kept as an answered turn and its question goes back to the draft")
    func failedTurnRestoresDraft() async throws {
        let support = try makeTempSupport()
        defer { try? FileManager.default.removeItem(at: support) }
        let reply = replyEnvelope(["answer": "First answer.", "proposals": []])
        var live = ChatSession(support: support)
        await live.ask("First", context: board, material: sampleMaterial(support: support), run: FakeChatRunner([echoReply(reply)]))
        let before = live.turns

        live.begin("Second question", context: board)
        #expect(live.turns.count == 2)
        var copy = live
        let outcome = await copy.ask("Second question", context: board, material: sampleMaterial(support: support),
                                     run: FakeChatRunner([{ _, _ in CommandResult(status: 1, out: "", err: "offline") }]))
        #expect(outcome == .failed(question: "Second question"))
        #expect(copy.turns == before)
        #expect(copy.pendingTurn == nil)
        #expect(copy.problem != nil)
        #expect(!copy.working)
        #expect(chatDraft(after: outcome, current: "") == "Second question")
        #expect(chatDraft(after: outcome, current: "and more") == "Second question and more")
        #expect(chatDraft(after: .answered, current: "") == "")
        #expect(chatDraft(after: .answered, current: "next") == "next")
    }

    @Test("CF-272 New chat while a turn is pending leaves the new chat empty")
    func newChatDuringPendingTurn() async throws {
        let support = try makeTempSupport()
        defer { try? FileManager.default.removeItem(at: support) }
        let reply = replyEnvelope([
            "answer": "Proposed.",
            "proposals": [["id": "p1", "kind": "editText", "card": "CF-12", "before": "Old description.", "after": "New description.", "why": "Clearer"]],
        ])
        let owner = ChatOwner()
        var live = ChatSession(support: support)
        live.owner = owner
        live.begin("Rewrite CF-12", context: board)
        var copy = live
        let runner = FakeChatRunner([{ args, dir in
            // New chat pressed while the agent was answering.
            owner.revoke()
            return echoReply(reply)(args, dir)
        }])
        live.owner = ChatOwner()
        live.newChat()
        #expect(live.turns.isEmpty)
        #expect(!live.working)
        await copy.ask("Rewrite CF-12", context: board, material: sampleMaterial(support: support), run: runner)
        // The old turn's copy is never published (the app's epoch check) and it wrote no proposals file.
        #expect(live.turns.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: ChatProposalStore(support: support).fileURL.path))
    }

    @Test("CF-272 F1 an answer with a malformed proposal keeps the answered turn and its withheld proposal, and restores the draft")
    func answerWithProblemRestoresDraft() async throws {
        let support = try makeTempSupport()
        defer { try? FileManager.default.removeItem(at: support) }
        let malformed = replyEnvelope([
            "answer": "Here is an edit for CF-12.",
            "proposals": [["id": "p1", "kind": "editText", "card": "CF-12", "before": "Old description.", "after": "Updated description.",
                           "why": "Clarify", "unknownField": "should be rejected"]],
        ])
        var live = ChatSession(support: support)
        live.begin("Edit CF-12", context: board)
        var copy = live
        let outcome = await copy.ask("Edit CF-12", context: board, material: sampleMaterial(support: support),
                                     run: FakeChatRunner([echoReply(malformed), echoReply(malformed)]))
        #expect(outcome == .answeredWithProblem(question: "Edit CF-12"))
        #expect(copy.problem?.contains("unknownField") == true)
        #expect(copy.turns.count == 1)
        #expect(!copy.turns[0].pending)
        #expect(copy.turns[0].answer == "Here is an edit for CF-12.")
        guard case .refused = copy.turns[0].proposals.first?.state else {
            Issue.record("Expected the malformed proposal to stay withheld as .refused")
            return
        }
        #expect(chatDraft(after: outcome, current: "") == "Edit CF-12")
        // The turn records the problem, so it shows as failed rather than as an ordinary answer.
        #expect(copy.turns[0].problem?.contains("unknownField") == true)
    }

    @Test("CF-272 F2 ask with another question than the pending one replaces the pending bubble instead of answering it")
    func mismatchedPendingQuestionIsReplaced() async throws {
        let support = try makeTempSupport()
        defer { try? FileManager.default.removeItem(at: support) }
        let reply = replyEnvelope(["answer": "Answer to B.", "proposals": []])
        var session = ChatSession(support: support)
        session.begin("Question A", context: board)
        let deliverables = ChatScreenContext(screen: "Deliverables", project: "Storefront", deliverable: "Checkout refresh")
        await session.ask("Question B", context: deliverables, material: sampleMaterial(support: support), run: FakeChatRunner([echoReply(reply)]))
        #expect(session.turns.count == 1)
        #expect(session.turns[0].question == "Question B")
        #expect(session.turns[0].context == deliverables)
        #expect(session.turns[0].answer == "Answer to B.")
        // Same question on another screen also gets its own bubble with the right context.
        session.begin("Question C", context: board)
        await session.ask("Question C", context: deliverables, material: sampleMaterial(support: support), run: FakeChatRunner([echoReply(reply)]))
        #expect(session.turns.map(\.question) == ["Question B", "Question C"])
        #expect(session.turns[1].context == deliverables)
    }

    @Test("CF-272 finish fills the pending turn, as the sample reply does")
    func finishFillsPendingTurn() {
        var session = ChatSession()
        let id = session.begin("Sample question", context: board)
        session.finish(ChatTurn(question: "Sample question", context: board, answer: "Canned answer."))
        #expect(session.turns.count == 1)
        #expect(session.turns[0].id == id)
        #expect(session.turns[0].answer == "Canned answer.")
        #expect(!session.turns[0].pending)
    }
}
