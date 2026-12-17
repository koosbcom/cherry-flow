import Foundation
import Testing
@testable import CherryCore

@Suite struct ProjectHoverCardTests {
    private func at(_ seconds: Double) -> Date { noon.addingTimeInterval(seconds) }

    @Test("S1 hover card lists rules and the four actions in order") func content() {
        let rules = ProjectRules(release: true, releaseSince: noon, text: "Write commit subjects in English\nKeep PRs small")
        let card = projectHoverCard(project: "Acme", rules: rules, canEdit: true, canCredentials: true)
        #expect(card.project == "Acme")
        #expect(card.lines == ["GitHub release on", "Write commit subjects in English", "Keep PRs small"])
        #expect(card.actions == [.rules, .credentials, .rename, .delete])

        let empty = projectHoverCard(project: "Acme", rules: nil, canEdit: true, canCredentials: true)
        #expect(empty.lines == ["No rules yet"])
        #expect(projectHoverCard(project: "Acme", rules: ProjectRules(), canEdit: true, canCredentials: true).lines == ["No rules yet"])

        let readOnly = projectHoverCard(project: "Acme", rules: rules, canEdit: false, canCredentials: true)
        #expect(readOnly.actions == [.rules, .credentials])
    }

    @Test("S1 credentials action is missing on the sample board") func sampleBoard() {
        let card = projectHoverCard(project: "Acme", rules: nil, canEdit: true, canCredentials: false)
        #expect(card.actions == [.rules, .rename, .delete])
        #expect(!card.actions.contains(.credentials))
        #expect(projectHoverCard(project: "Acme", rules: nil, canEdit: false, canCredentials: false).actions == [.rules])
    }

    @Test("S1 each action maps to its effect for that project") func effects() {
        #expect(projectCardEffect(.credentials, project: "Acme") == .openCredentials("Acme"))
        #expect(projectCardEffect(.rename, project: "Acme") == .rename("Acme"))
        #expect(projectCardEffect(.delete, project: "Acme") == .delete("Acme"))
        #expect(projectCardEffect(.rules, project: "Acme") == .openRules("Acme"))
        #expect(projectCardEffect(.rules, project: "Tiny Blog") == .openRules("Tiny Blog"))
    }

    @Test("S2 a saved release rule shows as on in the card after reload") func reload() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hover-card-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("project-rules.json")
        var rules = ProjectRules()
        rules.setRelease(true, now: noon)
        var book = ProjectRulesBook()
        book["Acme"] = rules
        try book.save(url: url)

        let again = ProjectRulesBook.load(url: url)
        let card = projectHoverCard(project: "Acme", rules: again["Acme"], canEdit: true, canCredentials: true)
        #expect(card.lines == ["GitHub release on"])
        #expect(projectHoverCard(project: "Tiny Blog", rules: again["Tiny Blog"], canEdit: true, canCredentials: true).lines == ["No rules yet"])
    }

    @Test("hover timer: opens after the delay, stays while the pointer is in the card, closes on Escape and after leaving both")
    func timer() {
        #expect(HoverCardTimer.openDelay == 0.4)
        #expect(HoverCardTimer.closeDelay == 0.3)
        var t = HoverCardTimer()
        #expect(!t.isOpen(at: noon))
        #expect(t.nextDeadline == nil)

        t.handle(.enterRow, at: at(0))
        #expect(t.nextDeadline == at(0.4))
        #expect(!t.isOpen(at: at(0.39)))
        #expect(t.isOpen(at: at(0.4)))
        t.tick(at: at(0.4))
        #expect(t.nextDeadline == nil)

        // Row to card: the close is pending while crossing the gap, and entering the card cancels it.
        t.handle(.leaveRow, at: at(1))
        #expect(t.nextDeadline == at(1.3))
        #expect(t.isOpen(at: at(1.2)))
        t.handle(.enterCard, at: at(1.2))
        #expect(t.nextDeadline == nil)
        #expect(t.isOpen(at: at(60)))

        // Back to the row from the card, then out of the row: closes 0.3 s after leaving both.
        t.handle(.enterRow, at: at(61))
        t.handle(.leaveCard, at: at(61.05))
        #expect(t.nextDeadline == nil)
        t.handle(.leaveRow, at: at(62))
        #expect(t.isOpen(at: at(62.29)))
        #expect(!t.isOpen(at: at(62.3)))
        t.tick(at: at(62.3))
        #expect(t.nextDeadline == nil)
        #expect(!t.isOpen(at: at(70)))

        // Escape closes at once, even with the pointer in the card, and nothing reopens it without a new hover.
        t.handle(.enterRow, at: at(100))
        t.handle(.enterCard, at: at(100.5))
        #expect(t.isOpen(at: at(100.5)))
        t.handle(.escape, at: at(101))
        #expect(!t.isOpen(at: at(101)))
        #expect(t.nextDeadline == nil)
        #expect(!t.isOpen(at: at(200)))

        // A click outside and a chosen action close at once too.
        t.handle(.enterRow, at: at(300))
        #expect(t.isOpen(at: at(300.4)))
        t.handle(.clickOutside, at: at(301))
        #expect(!t.isOpen(at: at(301)))
        t.handle(.enterRow, at: at(400))
        t.handle(.enterCard, at: at(400.6))
        t.handle(.actionChosen, at: at(401))
        #expect(!t.isOpen(at: at(401)))
        #expect(t.nextDeadline == nil)
    }

    @Test("a quick pass over the row never opens the card") func quickPass() {
        var t = HoverCardTimer()
        t.handle(.enterRow, at: at(0))
        t.handle(.leaveRow, at: at(0.2))
        #expect(t.nextDeadline == nil)
        #expect(!t.isOpen(at: at(0.4)))
        #expect(!t.isOpen(at: at(5)))

        // Re-entering starts a fresh delay from the new entry.
        t.handle(.enterRow, at: at(1))
        #expect(t.nextDeadline == at(1.4))
        #expect(!t.isOpen(at: at(1.3)))
        #expect(t.isOpen(at: at(1.4)))
    }

    @Test("a missed exit still closes: entering the row again after the close deadline starts over") func lateEvents() {
        var t = HoverCardTimer()
        t.handle(.enterRow, at: at(0))
        t.handle(.leaveRow, at: at(1))
        // No tick arrived; the next event comes long after the close deadline.
        t.handle(.enterRow, at: at(5))
        #expect(!t.isOpen(at: at(5.1)))
        #expect(t.nextDeadline == at(5.4))
        #expect(t.isOpen(at: at(5.4)))
    }

    @Test("closing at once forgets the pointer in the card: the next quick pass never opens it") func closeForgetsCard() {
        for close in [HoverCardEvent.escape, .clickOutside, .actionChosen] {
            var t = HoverCardTimer()
            t.handle(.enterRow, at: at(0))
            t.handle(.enterCard, at: at(0.5))
            t.handle(close, at: at(1))
            // The card vanished under the pointer, so no .leaveCard arrives.
            t.handle(.enterRow, at: at(2))
            t.handle(.leaveRow, at: at(2.2))
            #expect(!t.isOpen(at: at(2.4)), "\(close)")
            #expect(t.nextDeadline == nil, "\(close)")
            // A full hover after that still closes 0.3 s after leaving the row.
            t.handle(.enterRow, at: at(3))
            t.handle(.leaveRow, at: at(4))
            #expect(t.nextDeadline == at(4.3), "\(close)")
            #expect(!t.isOpen(at: at(4.3)), "\(close)")
        }
    }

    @Test("entering the card after it closed changes nothing") func lateEnterCard() {
        var t = HoverCardTimer()
        t.handle(.enterRow, at: at(0))
        t.handle(.leaveRow, at: at(1))
        t.handle(.enterCard, at: at(2))
        #expect(!t.isOpen(at: at(2)))
        #expect(t.nextDeadline == nil)
        t.handle(.enterRow, at: at(3))
        t.handle(.leaveRow, at: at(3.2))
        #expect(!t.isOpen(at: at(3.4)))
        // Entering the card before it opened is ignored too.
        t.handle(.enterRow, at: at(5))
        t.handle(.enterCard, at: at(5.1))
        t.handle(.leaveRow, at: at(5.2))
        #expect(!t.isOpen(at: at(5.4)))
    }

    @Test("a new row entry while the open is pending restarts the delay") func reentryRestartsDelay() {
        var t = HoverCardTimer()
        t.handle(.enterRow, at: at(0))
        // The leave in between was missed.
        t.handle(.enterRow, at: at(0.3))
        let deadline = at(0.3).addingTimeInterval(HoverCardTimer.openDelay)
        #expect(t.nextDeadline == deadline)
        #expect(!t.isOpen(at: at(0.4)))
        #expect(!t.isOpen(at: at(0.69)))
        #expect(t.isOpen(at: deadline))
    }

    @Test("a repeated leave keeps the first close deadline") func repeatedLeave() {
        var t = HoverCardTimer()
        t.handle(.enterRow, at: at(0))
        t.handle(.leaveRow, at: at(1))
        t.handle(.leaveRow, at: at(1.2))
        t.handle(.leaveCard, at: at(1.25))
        #expect(t.nextDeadline == at(1.3))
        #expect(!t.isOpen(at: at(1.3)))
    }

    @Test("ProjectHoverCard.swift sentences go through coreText") func machineRead() throws {
        let bare = untranslatedSentences(in: try sourceLines("Sources/CherryCore/ProjectHoverCard.swift"), allow: "ProjectRules")
        #expect(bare == [], "\(bare)")
    }
}
