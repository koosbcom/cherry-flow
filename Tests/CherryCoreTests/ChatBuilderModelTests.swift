import Foundation
import Testing
@testable import CherryCore

@Suite struct ChatBuilderModelTests {
    private let current = ChatBuilderModel(thread: "builder-thread", selection: "codex/test-builder")
    private let replacement = "antigravity/test-alternate"
    private let card = "CF-12"

    private var snapshot: CardSnapshot {
        CardSnapshot(card: card, title: "[Orchard] Import fruit", desc: "", list: .needsYou, builderModel: current)
    }

    private var proposal: ChatProposal {
        ChatProposal(id: "p1", kind: .changeModel, card: card, before: current.selection, model: replacement, why: "The last run stopped.")
    }

    private func checked() throws -> CheckedProposal {
        try validate(proposal, project: "Orchard", cards: [snapshot], modelChoices: [replacement]).get()
    }

    private func session(_ checked: CheckedProposal) -> ChatSession {
        ChatSession(turns: [ChatTurn(question: "Switch my builder", context: ChatScreenContext(screen: "Board"), proposals: [ChatProposalItem(checked: checked)])])
    }

    @Test func modelProposalRoundTripsAndAppliesOnceAfterConfirmation() throws {
        let reply = parseChatReply("""
        === CHAT REPLY ===
        {"answer":"Switch the builder.","proposals":[{"id":"p1","kind":"changeModel","card":"CF-12","before":"codex/test-builder","model":"antigravity/test-alternate","why":"The last run stopped."}]}
        === END ===
        """)
        #expect(reply.proposals == [proposal])
        let check = try checked()
        #expect(try JSONDecoder().decode(CheckedProposal.self, from: JSONEncoder().encode(check)) == check)
        var chat = session(check)
        let applied = chat.apply("p1", current: snapshot, modelChoices: [replacement], confirmedModelChange: true)
        let write = try #require(applied)
        #expect(chatDispatch(write, lists: [:]) == .changeModel(card: card, before: current, model: replacement))
        #expect(chat.apply("p1", current: snapshot, modelChoices: [replacement], confirmedModelChange: true) == nil)
    }

    @Test func cancelledConfirmationLeavesTheProposalReadyAndReturnsNoWrite() throws {
        var chat = session(try checked())
        #expect(chat.apply("p1", current: snapshot, modelChoices: [replacement]) == nil)
        #expect(chat.proposal(id: "p1")?.state == .ready)
    }

    @Test func rejectsUnknownModelsAndChoicesRemovedBeforeApply() throws {
        let choices = chatModelChoices(known: ["antigravity": ["test-alternate"], "unknown": ["test-model"]])
        #expect(choices.contains(replacement))
        #expect(!choices.contains("unknown/test-model"))
        #expect(!choices.contains("claudeAgent/claude-opus-5-5"))
        #expect(chatModelChoices(known: ["claudeAgent": ["claude-opus-5-5"]]) == ["claudeAgent/claude-opus-5-5"])
        #expect(throws: ChatRefusal.self) {
            try validate(proposal, project: "Orchard", cards: [snapshot], modelChoices: ["antigravity/different"]).get()
        }
        var chat = session(try checked())
        #expect(chat.apply("p1", current: snapshot, confirmedModelChange: true) == nil)
        guard case .refused? = chat.proposal(id: "p1")?.state else {
            Issue.record("Expected refusal for model no longer available")
            return
        }
    }

    @Test(arguments: [
        ChatBuilderModel(thread: "builder-thread", selection: "codex/another-model"),
        ChatBuilderModel(thread: "replacement-thread", selection: "codex/test-builder")
    ])
    func refusesAChangedModelOrBuilderThread(now: ChatBuilderModel) throws {
        var changed = snapshot
        changed.builderModel = now
        var chat = session(try checked())
        #expect(chat.apply("p1", current: changed, modelChoices: [replacement], confirmedModelChange: true) == nil)
        guard case .stale(_, fresh: nil)? = chat.proposal(id: "p1")?.state else {
            Issue.record("Expected stale model change to require a new proposal")
            return
        }
    }

    @Test func chatPromptShowsOnlySettingsChoicesAndReadsTheCurrentModelFromTheCardFile() throws {
        var task = ChatCard(id: card, title: snapshot.title, list: snapshot.list)
        task.builderModel = current
        let folder = URL(fileURLWithPath: "/tmp/chat-builder-model")
        var material = ChatMaterial(project: "Orchard", cards: [task], claude: folder, support: folder)
        material.modelChoices = [replacement]
        let prompt = chatPrompt(material: material, context: ChatScreenContext(screen: "Board"), filesFolder: folder, question: "Switch the builder")
        #expect(prompt.contains("\"kind\":\"changeModel\""))
        #expect(prompt.contains("Settings choices for `model`: \(replacement)"))
        #expect(chatFiles(material)["CF-12.md"]?.contains("Builder model: \(current.selection)") == true)
        #expect(ChatBuilderModel(thread: current.thread, output: """
        "chat fixture"  {"instanceId":"codex","model":"test-builder"}

        """) == current)
    }
}
