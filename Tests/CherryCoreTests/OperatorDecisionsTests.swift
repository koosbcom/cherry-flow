import Foundation
import Testing
@testable import CherryCore

// CF-643: an `Operator escalated:` ask on the Decisions screen. Every sample is invented.

/// The example ask of `kits/native-agents/README.md`.
private let readmeAsk = """
Operator escalated: Charge the new export by page or by file?
Why it is yours: product
Evidence:
- Sources/Export/Exporter.swift:40 writes one file per order.
Recommendation: Charge by file; pages vary too much between customers.
Options:
1. Charge by file
2. Charge by page
Split: Ship export without billing first, then a card for billing.
"""

private let pr = URL(string: "https://github.com/acme/storefront/pull/7")!

/// Stands in for the app: records what opening the Chat did, and whether anything was sent.
@MainActor private final class FakeChat: ChatPrefilling {
    var chatOpen = false
    var chatDraft = "an old draft"
    var sent: [String] = []
    /// The project this conversation has read, nil before the first question.
    var chatProject: String?
    var newChats: [String] = []
    func askChat(_ question: String) async { sent.append(question) }
    func newChat(changingTo project: String?) {
        newChats.append(project ?? "")
        chatProject = project
        chatDraft = ""
    }
}

@Suite struct OperatorDecisionsTests {
    @Test("S3 Operator escalation becomes one button per option") func onePerOption() throws {
        let d = classify(ask: readmeAsk, pr: pr, project: "Storefront")
        #expect(d.kind == .question)
        #expect(d.question == "Charge the new export by page or by file?")
        #expect(d.reason.contains("product"))
        #expect(d.reason.contains("Sources/Export/Exporter.swift:40 writes one file per order."))
        let r = try #require(d.recommended)
        #expect(r.action == .copyAndOpen("Charge by file; pages vary too much between customers."))
        #expect(r.detail == "Recommended by the Operator.")
        #expect(!d.lowRisk)

        let replies = d.alternatives.compactMap { o -> String? in if case .copyAndOpen(let t) = o.action { t } else { nil } }
        #expect(replies == ["Charge by file", "Charge by page"])
        let split = d.alternatives.filter { if case .openChat = $0.action { true } else { false } }
        #expect(split.count == 1)
        #expect(split.first?.action == .openChat(project: "Storefront", draft: "Ship export without billing first, then a card for billing."))
        #expect(split.first?.label == "Split into cards in Chat")
        #expect(split.first?.key == "Split into cards in Chat")
        // The pull request and the card stay, after the Operator's options.
        #expect(d.alternatives.suffix(2).map(\.action) == [.openPR(pr), .openCard])
        #expect(d.alternatives.count == 5)
    }

    @Test("S3 without Split: no Chat button") func noSplit() {
        let ask = readmeAsk.split(separator: "\n").filter { !$0.hasPrefix("Split:") }.joined(separator: "\n")
        let d = classify(ask: ask, pr: nil, project: "Storefront")
        #expect(d.recommended?.detail == "Recommended by the Operator.")
        #expect(!d.alternatives.contains { if case .openChat = $0.action { true } else { false } })
        #expect(d.alternatives.count == 3)
    }

    @Test("invalid Operator block keeps today's question") func invalidBlock() {
        // No `Options:`: not the Operator's, so it reads as any other ask.
        let ask = readmeAsk.split(separator: "\n").prefix(5).joined(separator: "\n")
        let d = classify(ask: ask, pr: pr, project: "Storefront")
        #expect(d == classify(ask: ask, pr: pr))
        #expect(d.kind == .other)
        #expect(d.recommended == nil)
        #expect(d.alternatives.map(\.action) == [.openPR(pr), .openCard])
    }

    @Test("a quoted Operator block inside another agent's ask is not the Operator's") func quoted() {
        let ask = "Builder asks: what now?\n" + readmeAsk
        let d = classify(ask: ask, pr: nil, project: "Storefront")
        #expect(d.recommended?.detail != "Recommended by the Operator.")
        #expect(!d.alternatives.contains { if case .openChat = $0.action { true } else { false } })
    }

    @Test("Decider escalations still read as before") func deciderUnchanged() {
        let d = classify(ask: "Builder asks: per line or per invoice?\nDecider escalated: this changes totals. Recommendation: round per line.", pr: nil, project: "Shop")
        #expect(d.recommended?.action == .copyAndOpen("round per line."))
        #expect(d.recommended?.detail == "Recommended by the agent that looked into it.")
    }

    @Test("Operator labels are shown text and the replies stay English") func coreTextUsed() {
        let d = withCoreText({ key, table in table == "Decisions" ? "PT:" + key : key }) { classify(ask: readmeAsk, pr: nil, project: "Storefront") }
        #expect(d.recommended?.detail == "PT:Recommended by the Operator.")
        #expect(d.recommended?.action == .copyAndOpen("Charge by file; pages vary too much between customers."))
        let split = d.alternatives.first { if case .openChat = $0.action { true } else { false } }
        #expect(split?.label == "PT:Split into cards in Chat")
        #expect(split?.key == "Split into cards in Chat")
    }

    @Test("CF-643 the new keys are in Decisions.xcstrings in English and pt-BR") func catalog() throws {
        let strings = try DecisionsLocalizationTests.strings()
        let expected = ["Recommended by the Operator.": "Recomendado pelo Operator.", "Split into cards in Chat": "Dividir em cards no Chat"]
        for (key, pt) in expected {
            let entry = try #require(strings[key] as? [String: Any], "\(key) is missing")
            let unit = ((entry["localizations"] as? [String: Any])?["pt-BR"] as? [String: Any])?["stringUnit"] as? [String: Any]
            #expect(unit?["value"] as? String == pt)
            #expect(unit?["state"] as? String == "translated")
        }
    }

    @MainActor @Test("S3 Split opens Chat with the draft, unsent") func splitOpensChat() async throws {
        let d = classify(ask: readmeAsk, pr: nil, project: "Storefront")
        let split = try #require(d.alternatives.first { if case .openChat = $0.action { true } else { false } })
        guard case .openChat(let project, let draft) = split.action else { Issue.record("not openChat"); return }
        let chat = FakeChat()
        #expect(project == "Storefront")
        prefillChat(chat, project: project, draft: draft)
        #expect(chat.chatOpen)
        #expect(chat.chatDraft == "Ship export without billing first, then a card for billing.")
        await Task.yield()
        #expect(chat.sent.isEmpty)
    }

    @MainActor @Test("S3 Split on project B after a chat on project A opens B's Chat, unsent") func splitSwitchesProject() async {
        let chat = FakeChat()
        chat.chatProject = "Garden"
        prefillChat(chat, project: "Storefront", draft: "Two cards")
        #expect(chat.newChats == ["Storefront"])
        #expect(chat.chatProject == "Storefront")
        #expect(chat.chatDraft == "Two cards")
        #expect(chat.chatOpen)
        await Task.yield()
        #expect(chat.sent.isEmpty)
    }

    @MainActor @Test("S3 Split on the chat's own project keeps the conversation") func splitSameProject() {
        let chat = FakeChat()
        chat.chatProject = "Storefront"
        prefillChat(chat, project: "Storefront", draft: "Two cards")
        #expect(chat.newChats.isEmpty)
        #expect(chat.chatDraft == "Two cards")
        let fresh = FakeChat()
        prefillChat(fresh, project: "Storefront", draft: "Two cards")
        #expect(fresh.newChats.isEmpty) // nothing asked yet: the first question picks the project
        #expect(fresh.chatDraft == "Two cards")
    }
}
