import Foundation
import Testing
@testable import CherryCore

/// Invented inputs for the chat prompt, built the same way for each language.
private func sampleChatPrompt(_ language: OutputLanguage?) -> String {
    let material = ChatMaterial(
        project: "Shop",
        cards: [],
        selected: "CF-12",
        repoFolders: ["acme/shop-api": URL(fileURLWithPath: "/w/shop-api", isDirectory: true)],
        history: ["acme/shop-api": "abc1234 Keep the cart\n 1 file changed"],
        vault: URL(fileURLWithPath: "/tmp/vaults/Shop", isDirectory: true),
        claude: URL(fileURLWithPath: "/usr/local/bin/claude"),
        support: URL(fileURLWithPath: "/tmp/cherry-flow-support", isDirectory: true)
    )
    let context = ChatScreenContext(screen: "Decisions", project: "Shop", decisionCard: "CF-12")
    let files = URL(fileURLWithPath: "/tmp/cherry-flow-chat-files", isDirectory: true)
    let attachments = [ChatAttachment(name: "crash.log", path: "/tmp/cherry-flow-support/chat/crash.log", bytes: 42)]
    let question = "O que você faria, e por quê?"
    guard let language else {
        return chatPrompt(material: material, context: context, filesFolder: files, question: question, attachments: attachments)
    }
    return chatPrompt(material: material, context: context, filesFolder: files, question: question, attachments: attachments, language: language)
}

// CF-420: the read-only chat helper answers in the app's language; every label the app parses stays English.
@Suite struct ChatPromptLanguageTests {
    @Test("CF-420 R1 the English chat prompt is byte-identical to its golden copy, with and without the language argument")
    func englishGolden() throws {
        let golden = try Data(contentsOf: packageRoot.appendingPathComponent("Tests/CherryCoreTests/Fixtures/prompts-en/chat.txt"))
        #expect(Array(sampleChatPrompt(nil).utf8) == Array(golden))
        #expect(Array(sampleChatPrompt(.en).utf8) == Array(golden))
        #expect(!sampleChatPrompt(.en).contains("Brazilian Portuguese"))
    }

    @Test("CF-420 R2 R3 the pt-BR chat prompt asks for Brazilian Portuguese and keeps delimiters, JSON keys and kinds verbatim")
    func ptBRPrompt() throws {
        let en = sampleChatPrompt(.en)
        let pt = sampleChatPrompt(.ptBR)

        // The English body is kept whole; the language block goes last.
        #expect(pt.hasPrefix(en + "\n\n"))
        let block = String(pt.dropFirst(en.count))
        #expect(block.contains("Write every free-text value in Brazilian Portuguese"))
        for reply in ["verdict", "note", "steps", "checklist", "compare", "labels", "each proposal's `after` and `why`"] {
            #expect(block.contains(reply), "the block names \(reply)")
        }

        // The verbatim list names everything the app parses.
        for item in ["`=== CHAT REPLY ===`", "`=== END ===`", "JSON keys", "block `type` values",
                     "`editTitle`", "`editText`", "`comment`", "`move`", "`create`", "`answerDecision`",
                     "`Backlog`", "`To Do`", "`Ready`", "`Discarded`", "card ids", "each `before` value", "the `[Shop] ` title prefix", "the `Depends on: none` value"] {
            #expect(block.contains(item), "verbatim list names \(item)")
        }

        // Delimiters, JSON keys and proposal kinds stay unchanged in the prompt itself.
        for item in ["=== CHAT REPLY ===", "=== END ===", "{\"blocks\": [...], \"proposals\": [...]}",
                     "{\"kind\":\"editTitle\",\"card\":\"CF-<n>\",\"before\":", "{\"kind\":\"editText\",", "{\"kind\":\"comment\",",
                     "{\"kind\":\"move\",", "\"list\":\"Backlog|To Do|Ready|Discarded\"", "{\"kind\":\"create\",\"list\":\"To Do|Backlog\"",
                     "{\"kind\":\"answerDecision\",", "\"after\":", "\"why\":"] {
            #expect(pt.contains(item), "pt-BR prompt keeps \(item)")
        }
    }

    @Test("CF-420 R4 the chat turn sends the language it is given: a pt-BR turn sends the pt-BR prompt")
    func sessionPassesLanguage() async throws {
        let support = FileManager.default.temporaryDirectory.appendingPathComponent("cf420-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: support) }
        let material = ChatMaterial(project: "Shop", cards: [], claude: URL(fileURLWithPath: "/usr/local/bin/claude"), support: support)
        let context = ChatScreenContext(screen: "Decisions", project: "Shop")

        for (language, portuguese) in [(OutputLanguage.ptBR, true), (.en, false)] {
            let runner = PromptCapture()
            var session = ChatSession(support: support)
            _ = await session.ask("O que você faria, e por quê?", context: context, material: material, language: language, run: runner)
            let prompt = try #require(runner.prompts.first)
            #expect(prompt.contains("Write every free-text value in Brazilian Portuguese") == portuguese)
        }
    }
}

/// Records each prompt the chat would send to Claude and answers with nothing, so the turn ends without a model.
private final class PromptCapture: CommandRunner, @unchecked Sendable {
    private let lock = NSLock()
    private var seen: [String] = []
    var prompts: [String] { lock.lock(); defer { lock.unlock() }; return seen }

    func run(_ args: [String], in dir: URL) -> CommandResult {
        if let dash = args.lastIndex(of: "--"), dash + 1 < args.count {
            lock.lock(); seen.append(args[dash + 1]); lock.unlock()
        }
        return CommandResult(status: 1, out: "", err: "no model in tests")
    }
}
