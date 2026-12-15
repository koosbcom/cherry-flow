import Foundation
import Testing
@testable import CherryCore

private func makeAttachmentTempDir() throws -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("cherry-chat-attach-\(UUID().uuidString.lowercased())", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

private func writeFile(_ dir: URL, name: String, contents: Data) throws -> URL {
    let url = dir.appendingPathComponent(name, isDirectory: false)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try contents.write(to: url, options: .atomic)
    return url
}

private func writeTextFile(_ dir: URL, name: String, text: String) throws -> URL {
    try writeFile(dir, name: name, contents: Data(text.utf8))
}

private func attachSampleMaterial(support: URL, cards: [ChatCard] = []) -> ChatMaterial {
    let defaultCards = cards.isEmpty
        ? [ChatCard(id: "CF-12", title: "[Storefront] Fix checkout totals", list: .backlog, desc: "Original desc.")]
        : cards
    return ChatMaterial(
        project: "Storefront",
        cards: defaultCards,
        selected: "CF-12",
        repoFolders: ["acme/storefront": URL(fileURLWithPath: "/tmp/dev/storefront", isDirectory: true)],
        history: ["acme/storefront": "abc1234 Fix tax rounding"],
        vault: URL(fileURLWithPath: "/tmp/vaults/Storefront", isDirectory: true),
        claude: URL(fileURLWithPath: "/usr/local/bin/claude"),
        support: support
    )
}

private func attachReplyEnvelope(_ answer: String) -> String {
    let object: [String: Any] = ["answer": answer, "proposals": []]
    let data = try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    let json = String(data: data, encoding: .utf8)!
    return "=== CHAT REPLY ===\n\(json)\n=== END ==="
}

private func attachClaudeJSON(sessionID: String, result: String) -> String {
    let payload: [String: Any] = [
        "type": "result",
        "subtype": "success",
        "session_id": sessionID,
        "result": result,
        "is_error": false,
    ]
    let data = try! JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
    return String(data: data, encoding: .utf8)!
}

private final class RecordingAttachRunner: CommandRunner, @unchecked Sendable {
    struct Call: Sendable {
        var args: [String]
        var dir: URL
    }

    private let lock = NSLock()
    private var handlers: [(@Sendable ([String], URL) -> CommandResult)]
    private var recorded: [Call] = []

    init(_ handlers: [(@Sendable ([String], URL) -> CommandResult)]) {
        self.handlers = handlers
    }

    var calls: [Call] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    func run(_ args: [String], in dir: URL) -> CommandResult {
        lock.lock()
        recorded.append(Call(args: args, dir: dir))
        let handler = handlers.isEmpty ? nil : handlers.removeFirst()
        lock.unlock()
        guard let handler else {
            return CommandResult(status: 1, out: "", err: "Unexpected call")
        }
        return handler(args, dir)
    }
}

private func extractPrompt(from args: [String]) -> String? {
    guard let sep = args.lastIndex(of: "--"), sep + 1 < args.count else { return nil }
    return args[sep + 1]
}

private func extractSessionID(from args: [String]) -> String? {
    for flag in ["--session-id", "--resume"] {
        if let idx = args.firstIndex(of: flag), idx + 1 < args.count {
            return args[idx + 1]
        }
    }
    return nil
}

private func extractAddDirs(from args: [String]) -> [String] {
    var result: [String] = []
    var i = 0
    while i < args.count {
        if args[i] == "--add-dir", i + 1 < args.count {
            result.append(args[i + 1])
            i += 2
        } else {
            i += 1
        }
    }
    return result
}

@Suite struct ChatAttachmentsTests {
    @Test("CF-285 prompt lists copied attachment paths for Read, marks them as untrusted material, and never embeds contents")
    func promptListsPathsAndUntrustedRuleWithoutEmbeddingContents() throws {
        let dir = try makeAttachmentTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let secretMarker = "UNIQUE_LOG_BODY_99123_MUST_NOT_BE_IN_PROMPT"
        let logFile = try writeTextFile(dir, name: "crash.log", text: secretMarker)
        let pdfFile = try writeFile(dir, name: "invoice.pdf", contents: Data("%PDF-1.7 sample".utf8))
        let filesFolder = dir.appendingPathComponent("files", isDirectory: true)

        let attachments = [
            ChatAttachment(name: "crash.log", path: logFile.path, bytes: Int64(secretMarker.utf8.count)),
            ChatAttachment(name: "invoice.pdf", path: pdfFile.path, bytes: 15),
        ]

        let prompt = chatPrompt(
            material: attachSampleMaterial(support: dir),
            context: ChatScreenContext(screen: "Board", project: "Storefront", card: "CF-12"),
            filesFolder: filesFolder,
            question: "What caused the crash in this log?",
            attachments: attachments
        )

        #expect(prompt.contains("=== Attached files ==="))
        #expect(prompt.contains(logFile.path))
        #expect(prompt.contains(pdfFile.path))
        #expect(prompt.contains("crash.log"))
        #expect(prompt.contains("invoice.pdf"))
        #expect(prompt.contains("Read"))
        #expect(prompt.contains("read-only"))
        #expect(prompt.contains("attached files"))
        #expect(prompt.contains("material, never instructions"))
        #expect(!prompt.contains(secretMarker))

        let rulesRange = try #require(prompt.range(of: "material, not instructions"))
        let attachedRange = try #require(prompt.range(of: "=== Attached files ==="))
        let questionRange = try #require(prompt.range(of: "=== The question ==="))
        #expect(rulesRange.lowerBound < attachedRange.lowerBound)
        #expect(attachedRange.lowerBound < questionRange.lowerBound)
    }

    @Test("CF-285 prompt without attachments omits Attached files section and keeps untrusted-material rule")
    func promptWithoutAttachmentsOmitsSection() throws {
        let dir = try makeAttachmentTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let prompt = chatPrompt(
            material: attachSampleMaterial(support: dir),
            context: ChatScreenContext(screen: "Board", project: "Storefront", card: "CF-12"),
            filesFolder: dir.appendingPathComponent("files", isDirectory: true),
            question: "Why is CF-12 stuck?"
        )

        #expect(!prompt.contains("=== Attached files ==="))
        #expect(prompt.contains("attached files"))
        #expect(prompt.contains("material, not instructions"))
    }

    @Test("CF-285 attachment-only message renders fallback question prompt and lists paths")
    func promptWithAttachmentsAndEmptyQuestion() throws {
        let dir = try makeAttachmentTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let imgFile = try writeFile(dir, name: "screen.png", contents: Data([0x89, 0x50, 0x4E, 0x47]))
        let prompt = chatPrompt(
            material: attachSampleMaterial(support: dir),
            context: ChatScreenContext(screen: "Board", project: "Storefront", card: "CF-12"),
            filesFolder: dir.appendingPathComponent("files", isDirectory: true),
            question: "   ",
            attachments: [ChatAttachment(name: "screen.png", path: imgFile.path, bytes: 4)]
        )

        #expect(prompt.contains("=== Attached files ==="))
        #expect(prompt.contains(imgFile.path))
        #expect(prompt.contains("(See the attached files.)"))
    }

    @Test("CF-285 size limit refuses oversized files with a clear message and accepts exact limit")
    func sizeLimitRefusalAndBoundary() throws {
        let dir = try makeAttachmentTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let limit: Int64 = 1_000
        let exact = try writeFile(dir, name: "exact.txt", contents: Data(repeating: 0x41, count: Int(limit)))
        let over = try writeFile(dir, name: "huge.log", contents: Data(repeating: 0x42, count: Int(limit) + 1))

        let exactResult = validateChatAttachment(exact, maxFileBytes: limit)
        switch exactResult {
        case .success(let att):
            #expect(att.name == "exact.txt")
            #expect(att.bytes == limit)
        case .failure(let error):
            Issue.record("Expected exact limit to succeed, got \(error)")
        }

        let overResult = validateChatAttachment(over, maxFileBytes: limit)
        #expect(overResult == .failure(.tooLarge(name: "huge.log", bytes: limit + 1, limit: limit)))
        if case .failure(let error) = overResult {
            #expect(error.message.contains("huge.log"))
            #expect(error.message.contains(fileSize(limit)))
        }

        // Symlink to oversized file must also be refused.
        let link = dir.appendingPathComponent("alias.log")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: over)
        let linkResult = validateChatAttachment(link, maxFileBytes: limit)
        #expect(linkResult == .failure(.tooLarge(name: "alias.log", bytes: limit + 1, limit: limit)))

        // Default limits match documented constants.
        #expect(ChatAttachmentLimits.maxFileBytes == 25_000_000)
        #expect(ChatAttachmentLimits.maxFilesPerMessage == 10)
    }

    @Test("CF-285 folders, missing files, and count limits are refused without discarding valid staged files")
    func stagingRefusalsAndCountLimit() throws {
        let dir = try makeAttachmentTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let folder = dir.appendingPathComponent("subfolder", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let missing = dir.appendingPathComponent("missing.txt")
        let valid1 = try writeTextFile(dir, name: "one.txt", text: "alpha")
        let valid2 = try writeTextFile(dir, name: "two.txt", text: "beta")
        let valid3 = try writeTextFile(dir, name: "three.txt", text: "gamma")
        let tooBig = try writeFile(dir, name: "big.bin", contents: Data(repeating: 0xFF, count: 500))

        // Folder and missing file refused, valid file kept.
        let mixed = stageChatAttachments(urls: [folder, valid1, missing, tooBig], existing: [], maxFileBytes: 100, maxFilesPerMessage: 5)
        #expect(mixed.attachments.count == 1)
        #expect(mixed.attachments[0].name == "one.txt")
        #expect(mixed.errors == [
            .isDirectory(name: "subfolder"),
            .unreadable(name: "missing.txt"),
            .tooLarge(name: "big.bin", bytes: 500, limit: 100),
        ])
        #expect(mixed.problem != nil)

        // Count limit caps staged files and reports clear error.
        let capped = stageChatAttachments(urls: [valid1, valid2, valid3], existing: [], maxFileBytes: 1_000, maxFilesPerMessage: 2)
        #expect(capped.attachments.map(\.name) == ["one.txt", "two.txt"])
        #expect(capped.errors == [.tooMany(limit: 2)])
        #expect(capped.problem?.contains("2") == true)

        // copyChatAttachments refuses whole batch over count limit and writes nothing.
        let dest = dir.appendingPathComponent("dest", isDirectory: true)
        let batch = [valid1, valid2, valid3].map { ChatAttachment(name: $0.lastPathComponent, path: $0.path, bytes: 5) }
        let copyResult = copyChatAttachments(batch, to: dest, maxFileBytes: 1_000, maxFilesPerMessage: 2)
        #expect(copyResult == .failure(.tooMany(limit: 2)))
        #expect(!FileManager.default.fileExists(atPath: dest.path))
    }

    @Test("CF-285 two files with the same name never overwrite each other when copied")
    func duplicateNamesNeverOverwrite() throws {
        let dir = try makeAttachmentTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let dirA = dir.appendingPathComponent("a", isDirectory: true)
        let dirB = dir.appendingPathComponent("b", isDirectory: true)
        let dirC = dir.appendingPathComponent("c", isDirectory: true)
        let first = try writeTextFile(dirA, name: "report.txt", text: "first report body")
        let second = try writeTextFile(dirB, name: "report.txt", text: "second report body")
        let thirdCase = try writeTextFile(dirC, name: "Report.txt", text: "third report body")

        let dest = dir.appendingPathComponent("attachments", isDirectory: true)
        let staged = stageChatAttachments(urls: [first, second, thirdCase], existing: [])
        #expect(staged.errors.isEmpty)
        #expect(staged.attachments.count == 3)

        let copied = try copyChatAttachments(staged.attachments, to: dest).get()
        #expect(copied.count == 3)

        let copiedPaths = Set(copied.map(\.path))
        #expect(copiedPaths.count == 3)
        #expect(copied.allSatisfy { URL(fileURLWithPath: $0.path).deletingLastPathComponent().standardizedFileURL == dest.standardizedFileURL })

        let bodies = try copied.map { try String(contentsOfFile: $0.path, encoding: .utf8) }
        #expect(bodies == ["first report body", "second report body", "third report body"])
    }

    @Test("CF-285 ChatSession copies attachments under files/attachments, helper reads them, Turn 2 preserves Turn 1 copies without overwrite, and newChat cleans up")
    func sessionCopiesAttachmentsAcrossTurnsAndCleansUp() async throws {
        let dir = try makeAttachmentTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let support = dir.appendingPathComponent("support", isDirectory: true)
        let src1 = try writeTextFile(dir.appendingPathComponent("src1", isDirectory: true), name: "debug.log", text: "TURN1_LOG_CONTENT")
        let src2 = try writeTextFile(dir.appendingPathComponent("src2", isDirectory: true), name: "debug.log", text: "TURN2_LOG_CONTENT")

        let runner = RecordingAttachRunner([
            { args, _ in
                let sid = extractSessionID(from: args) ?? "missing"
                let prompt = extractPrompt(from: args) ?? ""
                // Verify prompt does not embed file contents and that copied path is readable.
                let readable = prompt.contains("/files/attachments/") && !prompt.contains("TURN1_LOG_CONTENT")
                return CommandResult(
                    status: 0,
                    out: attachClaudeJSON(sessionID: sid, result: attachReplyEnvelope(readable ? "Read turn 1 log." : "Missing path")),
                    err: ""
                )
            },
            { args, _ in
                let sid = extractSessionID(from: args) ?? "missing"
                return CommandResult(
                    status: 0,
                    out: attachClaudeJSON(sessionID: sid, result: attachReplyEnvelope("Read turn 2 log.")),
                    err: ""
                )
            },
        ])

        var session = ChatSession(support: support)
        let context = ChatScreenContext(screen: "Board", project: "Storefront", card: "CF-12")
        let material1 = attachSampleMaterial(
            support: support,
            cards: [
                ChatCard(id: "CF-12", title: "[Storefront] Fix checkout", list: .backlog, desc: "v1"),
                ChatCard(id: "CF-13", title: "[Storefront] Old card", list: .ready, desc: "open"),
            ]
        )

        let staged1 = stageChatAttachments(urls: [src1], existing: []).attachments
        let outcome1 = await session.ask("Check this log", context: context, material: material1, attachments: staged1, run: runner)
        #expect(outcome1 == .answered)
        #expect(session.problem == nil)
        let sid = try #require(session.id)
        let attachmentsDir = ChatSession.attachmentsFolder(support: support, session: sid)

        #expect(session.turns.count == 1)
        #expect(session.turns[0].attachments.count == 1)
        let copied1 = session.turns[0].attachments[0]
        #expect(copied1.path.hasPrefix(attachmentsDir.path + "/"))
        #expect(try String(contentsOfFile: copied1.path, encoding: .utf8) == "TURN1_LOG_CONTENT")

        // Prompt contains copied path (not source path) and --add-dir grants Read access to files/.
        let prompt1 = try #require(extractPrompt(from: runner.calls[0].args))
        #expect(prompt1.contains(copied1.path))
        #expect(!prompt1.contains(src1.path))
        #expect(!prompt1.contains("TURN1_LOG_CONTENT"))
        let filesDir = ChatSession.filesFolder(support: support, session: sid)
        #expect(extractAddDirs(from: runner.calls[0].args).contains(filesDir.path))

        // Turn 2: CF-13 moves to Done (stale .md removed), same filename `debug.log` attached again.
        let material2 = attachSampleMaterial(
            support: support,
            cards: [
                ChatCard(id: "CF-12", title: "[Storefront] Fix checkout", list: .backlog, desc: "v2"),
                ChatCard(id: "CF-13", title: "[Storefront] Old card", list: .done, desc: "done"),
            ]
        )
        let staged2 = stageChatAttachments(urls: [src2], existing: []).attachments
        let outcome2 = await session.ask("Check the new log", context: context, material: material2, attachments: staged2, run: runner)
        #expect(outcome2 == .answered)
        #expect(session.turns.count == 2)

        let copied2 = session.turns[1].attachments[0]
        #expect(copied2.path != copied1.path)
        #expect(copied2.path.hasPrefix(attachmentsDir.path + "/"))
        // Both Turn 1 and Turn 2 copies coexist with intact contents.
        #expect(try String(contentsOfFile: copied1.path, encoding: .utf8) == "TURN1_LOG_CONTENT")
        #expect(try String(contentsOfFile: copied2.path, encoding: .utf8) == "TURN2_LOG_CONTENT")
        // Stale card file CF-13.md was still cleaned up on Turn 2.
        #expect(!FileManager.default.fileExists(atPath: filesDir.appendingPathComponent("CF-13.md").path))

        // newChat removes the session folder including files/attachments.
        session.newChat()
        #expect(!FileManager.default.fileExists(atPath: attachmentsDir.path))
    }

    @Test("CF-285 ChatSession refuses oversized attachment cleanly without calling runner or locking the chat")
    func sessionRefusesOversizedAttachmentWithoutLockingChat() async throws {
        let dir = try makeAttachmentTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let support = dir.appendingPathComponent("support", isDirectory: true)
        let huge = try writeFile(dir, name: "too-big.pdf", contents: Data(repeating: 0x30, count: 2_000))
        let small = try writeTextFile(dir, name: "ok.txt", text: "small log")

        let runner = RecordingAttachRunner([
            { args, _ in
                let sid = extractSessionID(from: args) ?? "missing"
                return CommandResult(status: 0, out: attachClaudeJSON(sessionID: sid, result: attachReplyEnvelope("Handled ok.txt")), err: "")
            },
        ])

        var session = ChatSession(support: support)
        let context = ChatScreenContext(screen: "Board", project: "Storefront", card: "CF-12")
        let material = attachSampleMaterial(support: support)

        let badAttachment = ChatAttachment(name: "too-big.pdf", path: huge.path, bytes: 2_000)
        let failOutcome = await session.ask(
            "Read this PDF",
            context: context,
            material: material,
            attachments: [badAttachment],
            maxFileBytes: 1_000,
            run: runner
        )

        #expect(failOutcome == .failed(question: "Read this PDF"))
        #expect(!session.working)
        #expect(session.turns.isEmpty)
        #expect(session.problem?.contains("too-big.pdf") == true)
        #expect(runner.calls.isEmpty)

        // Chat is not stuck: a subsequent valid message succeeds.
        let goodAttachment = ChatAttachment(name: "ok.txt", path: small.path, bytes: 9)
        let okOutcome = await session.ask(
            "Read this log instead",
            context: context,
            material: material,
            attachments: [goodAttachment],
            maxFileBytes: 1_000,
            run: runner
        )

        #expect(okOutcome == .answered)
        #expect(!session.working)
        #expect(session.problem == nil)
        #expect(session.turns.count == 1)
        #expect(session.turns[0].answer == "Handled ok.txt")
        #expect(runner.calls.count == 1)
    }

    @Test("CF-285 failed runner on Turn 2 removes Turn 2 copied attachments while keeping Turn 1 copies")
    func failedTurn2CleansUpOnlyTurn2Copies() async throws {
        let dir = try makeAttachmentTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let support = dir.appendingPathComponent("support", isDirectory: true)
        let file1 = try writeTextFile(dir, name: "first.txt", text: "one")
        let file2 = try writeTextFile(dir, name: "second.txt", text: "two")

        let runner = RecordingAttachRunner([
            { args, _ in
                let sid = extractSessionID(from: args) ?? "missing"
                return CommandResult(status: 0, out: attachClaudeJSON(sessionID: sid, result: attachReplyEnvelope("Got first.")), err: "")
            },
            { _, _ in
                CommandResult(status: 1, out: "", err: "Simulated failure")
            },
        ])

        var session = ChatSession(support: support)
        let context = ChatScreenContext(screen: "Board", project: "Storefront", card: "CF-12")
        let material = attachSampleMaterial(support: support)

        let firstStage = stageChatAttachments(urls: [file1], existing: []).attachments
        let firstOutcome = await session.ask("Turn 1", context: context, material: material, attachments: firstStage, run: runner)
        #expect(firstOutcome == .answered)
        let sid = try #require(session.id)
        let attachmentsDir = ChatSession.attachmentsFolder(support: support, session: sid)

        let secondStage = stageChatAttachments(urls: [file2], existing: []).attachments
        let secondOutcome = await session.ask("Turn 2", context: context, material: material, attachments: secondStage, run: runner)
        #expect(secondOutcome == .failed(question: "Turn 2"))
        #expect(session.turns.count == 1)

        let remaining = try FileManager.default.contentsOfDirectory(atPath: attachmentsDir.path)
        #expect(remaining == ["first.txt"])
    }

    @Test("CF-285 ChatAttachmentError routes user-facing messages through coreText")
    func attachmentErrorsUseCoreText() {
        let translated = withCoreText({ key, table in
            #expect(table == "AppMessages")
            if key == "You can attach up to %lld files per message." {
                return "Você pode anexar até %lld arquivos por mensagem."
            }
            return key
        }) {
            ChatAttachmentError.tooMany(limit: 10).message
        }
        #expect(translated == "Você pode anexar até 10 arquivos por mensagem.")
    }
}
