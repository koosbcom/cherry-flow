import Foundation
import Testing
@testable import CherryCore

// CF-312: "Mark as delivered" on the Decisions screen. Every sample is invented.

private func task(_ list: ListKind, id: String = "CF-9") -> TaskItem {
    TaskItem(id: id, shortLink: id, url: URL(string: "cherryflow://card/\(id)")!, project: "Garden", title: "Water schedule", list: list, status: "", running: false, repo: "acme/garden")
}

private func decision(_ list: ListKind?) -> Decision {
    var d = classify(ask: "Builder asks: the work is already on main. Close it as a no-op?", pr: nil)
    d.card = list.map { task($0) }
    d.ask = TrelloComment(at: ago(30), text: "Builder asks: the work is already on main. Close it as a no-op?", id: "c41")
    return d
}

private let utc = TimeZone(identifier: "UTC")!

/// Records each step in order, as CherryAgent would see them.
private actor World {
    var log: [String] = []
    func add(_ s: String) { log.append(s) }
}

private func steps(_ w: World, move status: Int? = 200, commentFails: Bool = false) -> DeliveredSteps {
    DeliveredSteps(
        moveToDone: { await w.add("move Done"); return (status, status == 200 ? "" : "refused") },
        comment: { text in await w.add("comment " + text); return commentFails ? SendBackProblem(message: "CherryAgent did not answer.") : nil })
}

@Suite struct MarkDeliveredTests {
    @Test("S5 AC1 the action is offered for a card in Needs you, and for no other card") func onlyNeedsYou() {
        #expect(decision(.needsYou).canMarkDelivered)
        for list in ListKind.allCases where list != .needsYou { #expect(!decision(list).canMarkDelivered, "\(list)") }
        #expect(!decision(nil).canMarkDelivered) // a decision with no card, such as the access digest
    }

    @Test("S1 AC2 marking moves the card to Done first, then posts one comment") func movesThenComments() async throws {
        let w = World()
        let out = try await performMarkDelivered(decision(.needsYou), reason: "", now: noon, timeZone: utc, steps: steps(w)).get()
        let log = await w.log
        #expect(log.count == 2 && log[0] == "move Done" && log[1].hasPrefix("comment Marked delivered |"))
        #expect(out.commented && log[1] == "comment " + out.comment)
    }

    @Test("S2 the comment carries the date and the reason, when one was typed") func commentText() {
        let plain = deliveredComment(reason: "  ", at: noon, timeZone: utc)
        #expect(plain == "Marked delivered | Sergio marked this card delivered from Decisions on 2026-12-08 at 12:00 (+00:00). The work is already done; nothing more is built on this card.")
        let why = deliveredComment(reason: "Already on main since CF-200.\r\nAccepted twice.", at: noon, timeZone: utc)
        #expect(why == plain + "\nReason:\n> Already on main since CF-200.\n> Accepted twice.")
    }

    @Test("S3 AC3 the dispatcher never reads the comment as an answer or an override") func dispatcherIgnoresIt() {
        for reason in ["", "retry", "override: build it again", "go"] {
            let text = deliveredComment(reason: reason, at: noon, timeZone: utc)
            // The dispatcher's own rule: /^\s*[^|\n]{2,40} \|/ is a bot's comment, skipped by humanComments.
            #expect(looksSigned(text) && text.firstMatch(of: /^\s*[^|\n]{2,40} \|/) != nil)
            #expect(!text.lowercased().hasPrefix("override:") && !text.hasPrefix("Dispatcher |"))
            #expect(latestAsk([TrelloComment(at: noon, text: text)]) == nil) // not taken for a new ask either
        }
    }

    @Test("S3 AC3 once Done, no decision is shown for the card and its send-backs stop") func noResume() {
        // The board builds decisions from Needs you only, and a Done card offers nothing.
        #expect(!decision(.done).canMarkDelivered)
        var l = SendBackLedger()
        let plan = SendBackPlan(route: .builder(thread: "thread-build-7"), cardComment: "Sent back", builderMessage: "fix", head: "fb83cc2")
        l.followed["CF-9"] = SentBack(plan: plan, progress: SendBackProgress(told: true, commented: true, moved: true), at: ago(5))
        l.held["CF-8"] = HeldSendBack(note: "n", ask: TrelloComment(at: ago(9), text: "approve to ship."))
        l.handled["CF-8"] = TrelloComment(at: ago(9), text: "approve to ship.")
        l.delivered("CF-9")
        l.delivered("CF-8", owing: "Marked delivered | …")
        #expect(l.followed.isEmpty && l.held.isEmpty && l.handled.isEmpty)
        #expect(l.owed == ["CF-8": ["Marked delivered | …"]])
    }

    @Test("S3 a card the dispatcher moved on is left alone: no comment") func movedOn() async {
        let w = World()
        let r = await performMarkDelivered(decision(.needsYou), reason: "done", now: noon, steps: steps(w, move: 409))
        #expect(await w.log == ["move Done"])
        guard case .failure(let p) = r else { Issue.record("expected a refusal"); return }
        #expect(p.message == "The card changed since this decision was shown, so nothing was done. Look at it again.")
        let w2 = World()
        let down = await performMarkDelivered(decision(.needsYou), reason: "", now: noon, steps: steps(w2, move: nil))
        #expect(await w2.log == ["move Done"])
        if case .failure(let p2) = down { #expect(p2.message == "The card was not moved to Done: refused") } else { Issue.record("expected a failure") }
    }

    @Test("S5 a card outside Needs you, or a reason too long, changes nothing") func refusedBeforeAnything() async {
        let w = World()
        let wrong = await performMarkDelivered(decision(.verifying), reason: "", now: noon, steps: steps(w))
        let long = await performMarkDelivered(decision(.needsYou), reason: String(repeating: "a", count: deliveredReasonLimit + 1), now: noon, steps: steps(w))
        #expect(await w.log.isEmpty)
        if case .failure(let p) = wrong { #expect(p.message == "Only a card that waits in Needs you can be marked delivered.") } else { Issue.record("expected a refusal") }
        if case .failure(let p) = long { #expect(p.message == "The reason is 501 characters long; the most is 500.") } else { Issue.record("expected a refusal") }
        #expect(deliveredReasonProblem(String(repeating: "a", count: deliveredReasonLimit)) == nil)
    }

    @Test("AC2 a comment that fails is owed, not lost: the card is already Done") func commentOwed() async throws {
        let w = World()
        let out = try await performMarkDelivered(decision(.needsYou), reason: "", now: noon, steps: steps(w, commentFails: true)).get()
        #expect(!out.commented && out.comment.hasPrefix(deliveredSignature))
        var l = SendBackLedger()
        l.delivered("CF-9", owing: out.commented ? nil : out.comment)
        #expect(l.owed["CF-9"] == [out.comment])
    }

    @Test("AC1 AC3 the screen offers it for Needs you only, and the move depends on the ask shown") func appGlue() throws {
        let view = try sourceLines("Sources/CherryFlow/DecisionsView.swift").joined(separator: "\n")
        #expect(view.components(separatedBy: "if model.canMarkDelivered(decision) { deliveredField }").count == 2)
        let glue = try sourceLines("Sources/CherryFlow/AppModel+Delivered16.swift").joined(separator: "\n")
        #expect(glue.contains("guard d.canMarkDelivered, let id = d.card?.id else { return false }"))
        #expect(glue.contains("CherryWriter().move(card: id, toList: done, ifIn: needs, since: since)"))
        #expect(!glue.contains("CherryWriter().move(card: id, toList: done)"))
        #expect(glue.contains("forgetSendBacks(id, owing: outcome.commented ? nil : outcome.comment)"))
        // Nothing an agent reaches offers it (CherryStoreTests' MarkDeliveredStoreTests shows the refusals).
        #expect(!(try sourceLines("Sources/CherryStore/MCP.swift").joined().lowercased().contains("deliver")))
    }

    @Test("AC6 the action's text is in English and pt-BR (Decisions and MarkDelivered tables); the comment stays English") func localized() throws {
        let data = try Data(contentsOf: packageRoot.appendingPathComponent("Sources/CherryFlow/Resources/MarkDelivered.xcstrings"))
        #expect(catalogProblems(data).isEmpty)
        let strings = try #require((try JSONSerialization.jsonObject(with: data) as? [String: Any])?["strings"] as? [String: Any])
        #expect(strings["probe"] != nil)
        let decisions = try #require((try JSONSerialization.jsonObject(with: Data(contentsOf: packageRoot.appendingPathComponent("Sources/CherryFlow/Resources/Decisions.xcstrings"))) as? [String: Any])?["strings"] as? [String: Any])
        let portuguese = (((decisions["Mark as delivered"] as? [String: Any])?["localizations"] as? [String: Any])?["pt-BR"] as? [String: Any])?["stringUnit"] as? [String: Any]
        #expect(portuguese?["value"] as? String == "Marcar como entregue")
        let core = try sourceLines("Sources/CherryCore/MarkDelivered.swift")
        let keys = sourceLiterals(core).filter { $0.call == "coreText" && $0.argument == 0 && $0.label == nil }.map(\.text)
        #expect(keys.count >= 4)
        for key in keys { #expect(strings[key] != nil, "\(key) is not in MarkDelivered.xcstrings") }
        #expect(untranslatedSentences(in: core, allow: "MarkDelivered") == [])
        for file in ["Sources/CherryFlow/AppModel+Delivered16.swift", "Sources/CherryFlow/DecisionsView.swift"] {
            let lines = try sourceLines(file)
            #expect(unlocalizedLiterals(in: lines) == [], "\(file)")
        }
        #expect(untranslatedSentences(in: try sourceLines("Sources/CherryFlow/AppModel+Delivered16.swift"), allow: "MarkDelivered") == [])
        let file = packageRoot.appendingPathComponent("Tests/CherryCoreTests/Fixtures/machine-read/MarkDelivered.txt")
        #expect(parseMachineRead(try String(contentsOf: file, encoding: .utf8)).missingReason == [])
    }
}
