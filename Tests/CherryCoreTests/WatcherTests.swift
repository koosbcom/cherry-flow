import Foundation
import Testing
@testable import CherryCore

private func later(_ seconds: Double) -> Date { noon.addingTimeInterval(seconds) }
private func asking(_ link: String, _ at: Date, _ phase: Phase = .asking) -> CardState { CardState(shortLink: link, phase: phase, phaseAt: at, askAt: at) }
private let gb: Int64 = 1_000_000_000

/// A pretend Mac: change what is on it, then let the watcher look.
private struct Desk {
    var watcher = Watcher()
    var now = noon
    var awakeSince = ago(600)
    var cards: [String: CardState] = [:]
    var readiness: [String: Readiness] = [:]
    var lists: [TrelloList] = []
    var comments: [String: [TrelloComment]] = [:]
    var t3: T3Activity?
    var saved: Date?
    var faults: [DispatcherFault] = []
    var free: Int64? = 100 * gb
    var answered: Set<String> = []
    var filesReadable = true, boardReadable = true, t3Settled = true

    mutating func look() -> (show: [Alert], remove: [String]) {
        let data = DispatcherData(cards: cards, readiness: readiness)
        let board = buildSnapshot(trello: lists, dispatcher: data, t3: t3, comments: comments, now: now)
        return watcher.look(Observation(now: now, awakeSince: awakeSince, dispatcher: filesReadable ? data : nil, stateSaved: saved ?? now, faults: faults, freeBytes: free, board: boardReadable ? board : nil, t3Settled: t3Settled, answered: answered))
    }
    /// The card and its question, as Trello shows them.
    mutating func onTrello(_ link: String, asks: String?, at: Date) {
        lists = [TrelloList(name: "Needs Sergio", cards: (lists.first?.cards ?? []) + [card(link, "[Storefront] Task \(link)")])]
        if let asks { comments["id-\(link)", default: []].append(TrelloComment(at: at.addingTimeInterval(-1), text: "Dispatcher | Sergio ask: \(asks)")) }
    }
    mutating func restart() throws { watcher = try JSONDecoder().decode(Watcher.self, from: JSONEncoder().encode(watcher)) }
}

@Suite struct WatcherTests {
    @Test("B1 says nothing about what was already there") func first() throws {
        var d = Desk()
        d.cards = ["id-A": asking("A", ago(60))]; d.onTrello("A", asks: "Builder asks: old?", at: ago(60))
        let start = d.look()
        #expect(start.show.isEmpty)
        try d.restart() // something arrives while the app is closed
        d.now = later(3600); d.cards["id-B"] = asking("B", later(1800)); d.onTrello("B", asks: "Builder asks: new?", at: later(1800))
        let next = d.look()
        #expect(next.show.map(\.card) == ["id-B"])
    }

    @Test("B2 announces a new question once, with its text") func once() throws {
        var d = Desk()
        _ = d.look()
        d.now = later(10); d.cards = ["id-A": asking("A", later(5))]
        let before = d.look()
        #expect(before.show.isEmpty && d.watcher.waitingForText)
        d.now = later(20); d.onTrello("A", asks: "Builder asks: per line or per invoice?", at: later(5))
        let found = d.look()
        #expect(found.show.count == 1 && found.show.first?.kind == .decision && found.show.first.flatMap(attentionCue(for:)) == .decision)
        #expect(found.show.first?.title.contains("Task A") == true && found.show.first?.body.contains("per line or per invoice?") == true)
        #expect(!d.watcher.waitingForText)
        d.now = later(30)
        let again = d.look()
        try d.restart()
        let restarted = d.look()
        #expect(again.show.isEmpty && restarted.show.isEmpty)
        // the same card asks something new, and an old question must not stand in for it
        d.now = later(600); d.cards["id-A"] = asking("A", later(595))
        let old = d.look()
        #expect(old.show.isEmpty)
        d.comments["id-A"]?.append(TrelloComment(at: later(594), text: "Dispatcher | Sergio ask: Verifier asks: and now?"))
        let new = d.look()
        #expect(new.show.first?.body.contains("and now?") == true)
        // approvals and readiness questions count too
        d.now = later(700); d.cards["id-B"] = asking("B", later(695), .approval); d.readiness["id-C"] = Readiness(askAt: later(695), questions: 1)
        d.onTrello("B", asks: "approve to ship. Verifier PASS.", at: later(695)); d.onTrello("C", asks: "the decider escalated 1 readiness question(s):\n- Which region? (why: spend)", at: later(695))
        let both = d.look()
        #expect(Set(both.show.compactMap(\.card)) == ["id-B", "id-C"])
    }

    @Test("B3 does not wait for the text forever, or announce what was answered") func noText() {
        var d = Desk()
        _ = d.look()
        d.boardReadable = false
        d.now = later(10); d.cards = ["id-A": asking("A", later(5)), "id-B": asking("B", later(5)), "id-C": asking("C", later(5))]
        let start = d.look()
        #expect(start.show.isEmpty)
        d.now = later(60); d.cards["id-B"]?.phase = .building; d.cards["id-B"]?.phaseAt = later(50); d.answered = ["id-C"]
        _ = d.look()
        d.now = later(110)
        let found = d.look()
        #expect(found.show.map(\.card) == ["id-A"] && found.show.first?.body.isEmpty == false)
    }

    @Test("B4 sums up many, and takes back what no longer waits") func many() {
        var d = Desk()
        _ = d.look()
        d.now = later(100)
        for l in ["A", "B", "C", "D"] { d.cards["id-\(l)"] = asking(l, later(95)); d.onTrello(l, asks: "Builder asks: \(l)?", at: later(95)) }
        let four = d.look()
        #expect(four.show.count == 1 && four.show.first?.title.contains("4") == true)
        d.now = later(110); for l in ["A", "B", "C"] { d.cards["id-\(l)"]?.phase = .building }
        let some = d.look()
        #expect(some.remove.isEmpty)
        d.filesReadable = false
        let blind = d.look()
        #expect(blind.remove.isEmpty) // unreadable is not answered
        d.filesReadable = true; d.cards["id-D"]?.phase = .building
        let all = d.look()
        #expect(all.remove == four.show.map(\.id))
        d.now = later(200); d.cards["id-E"] = asking("E", later(195)); d.onTrello("E", asks: "Builder asks: E?", at: later(195))
        let one = d.look()
        d.cards["id-E"] = nil
        let gone = d.look()
        #expect(one.show.count == 1 && gone.remove == one.show.map(\.id))
    }

    @Test("B5 a lost answer is not a new question, a new access list is") func lostAndAccess() {
        var d = Desk()
        _ = d.look()
        d.now = later(10); d.cards = ["id-A": asking("A", later(5))]; d.onTrello("A", asks: "Builder asks: A?", at: later(5))
        let first = d.look()
        d.now = later(300); d.cards["id-A"]?.askAt = later(290)
        let lost = d.look()
        #expect(first.show.count == 1 && lost.show.isEmpty && lost.remove.isEmpty)
        d.onTrello("X", asks: "these cards wait in To Do for access that does not exist on this Mac yet:\n- A task: a key", at: later(300))
        let list = d.look(), same = d.look()
        #expect(list.show.map(\.card) == ["id-X"] && same.show.isEmpty)
        d.now = later(90_000); d.comments["id-X"]?.append(TrelloComment(at: later(89_990), text: "Dispatcher | Sergio ask: these cards wait in To Do for access that does not exist on this Mac yet:\n- Another task: a key"))
        let next = d.look()
        #expect(next.show.map(\.card) == ["id-X"])
    }

    @Test("B6 announces a stuck agent once per phase, without sound") func stuck() {
        func working(_ link: String, since: Date) -> CardState { CardState(shortLink: link, phase: .building, phaseAt: since, builder: "t-\(link)") }
        var d = Desk()
        d.lists = [TrelloList(name: "Building", cards: [card("OLD"), card("NEW", "[Storefront] Slow one")])]
        d.cards = ["id-OLD": working("OLD", since: ago(120)), "id-NEW": working("NEW", since: ago(20))]
        d.t3Settled = false
        _ = d.look() // T3 is read a moment later, and OLD was already stuck
        d.t3Settled = true; d.t3 = T3Activity([T3Thread(id: "t-OLD", updatedAt: ago(60), active: true), T3Thread(id: "t-NEW", updatedAt: ago(20), active: true)])
        let start = d.look()
        #expect(start.show.isEmpty)
        d.now = later(11 * 60)
        let found = d.look(), again = d.look()
        #expect(found.show.map(\.card) == ["id-NEW"] && found.show.first?.kind == .stuck && found.show.first.flatMap(attentionCue(for:)) == .error)
        #expect(found.show.first?.title.contains("Slow one") == true && found.show.first?.body.contains("31 min") == true)
        #expect(again.show.isEmpty)
        let t3 = d.t3
        d.t3 = nil; _ = d.look(); d.t3 = t3
        let back = d.look()
        #expect(back.show.isEmpty) // T3 was away for a moment, nothing changed
        d.now = later(36_000); d.cards["id-NEW"] = working("NEW", since: later(30_000)); d.awakeSince = later(35_900)
        let woke = d.look()
        #expect(woke.show.isEmpty)
        d.now = later(36_300)
        let after = d.look()
        #expect(after.show.map(\.card) == ["id-NEW"]) // a new phase
    }

    @Test("B7 announces a silent dispatcher once, and takes it back") func silent() throws {
        var d = Desk()
        d.saved = ago(2.9)
        let fine = d.look()
        d.saved = ago(3.1)
        let down = d.look()
        #expect(fine.show.isEmpty && down.show.count == 1 && down.show.first?.kind == .dispatcher && down.show.first.flatMap(attentionCue(for:)) == .error)
        try d.restart()
        let same = d.look()
        #expect(same.show.isEmpty)
        d.saved = noon
        let up = d.look()
        #expect(up.show.isEmpty && up.remove == down.show.map(\.id))
        d.now = later(3600); d.awakeSince = later(3500) // asleep meanwhile
        let woke = d.look()
        #expect(woke.show.isEmpty && woke.remove.isEmpty)
        d.now = later(3700)
        let still = d.look()
        #expect(still.show.count == 1)
    }

    @Test("B8 notices a dispatcher that keeps failing") func failing() {
        var d = Desk()
        func fault(_ minutes: Double, fatal: Bool) -> DispatcherFault { DispatcherFault(at: ago(minutes), message: "no space left on device", fatal: fatal) }
        d.faults = [fault(40, fatal: true), fault(5, fatal: true), fault(4, fatal: true)] + (1...9).map { fault(Double($0) / 2, fatal: false) }
        let few = d.look()
        #expect(few.show.isEmpty)
        d.faults.append(fault(1, fatal: true))
        let crashes = d.look(), same = d.look()
        #expect(crashes.show.map(\.kind) == [.dispatcher] && crashes.show.first?.body.contains("no space left") == true && same.show.isEmpty)
        d.now = later(601)
        let calm = d.look()
        #expect(calm.remove == crashes.show.map(\.id))
        d.faults = (1...10).map { DispatcherFault(at: later(601 - Double($0) * 30), message: "fetch failed", fatal: false) }
        let rounds = d.look()
        #expect(rounds.show.first?.body.contains("fetch failed") == true)
    }

    @Test("B9 warns before the disk is full") func disk() {
        var d = Desk()
        func at(_ bytes: Int64?) -> (show: [Alert], remove: [String]) { d.free = bytes; return d.look() }
        let enough = at(10 * gb), low = at(10 * gb - 1), lower = at(2 * gb), unknown = at(nil), better = at(12 * gb), worse = at(9 * gb)
        #expect(enough.show.isEmpty && low.show.map(\.kind) == [.disk] && low.show.first.flatMap(attentionCue(for:)) == .error)
        #expect(lower.show.isEmpty && unknown.remove.isEmpty && better.remove.isEmpty && worse.show.isEmpty)
        let good = at(15 * gb), again = at(9 * gb)
        #expect(good.remove == low.show.map(\.id) && again.show.count == 1)
    }

    @Test("B10 reads the dispatcher's own errors") func faults() {
        let log = """
        {"t":"2026-12-08T10:00:00.000Z","error":"fatal: too old"}
        {"t":"2026-12-08T11:59:00.000Z","error":"fatal: ENOSPC: no space left on device"}
        {"t":"2026-12-08T11:59:10.000Z","card":"AAAA1111","error":"fatal: not its own"}
        {"t":"2026-12-08T11:59:20.000Z","error":"tick: fetch failed"}
        {"t":"2026-12-08T11:59:30.000Z","error":"groom: something"}
        {"t":"2026-12-08T11:59:40.000Z","note":"dispatcher up"}
        {"t":"2026-12-08T11:59:50.000Z","error":"fat
        """
        #expect(loadFaults(json(log), since: ago(60)) == [DispatcherFault(at: ago(1), message: "ENOSPC: no space left on device", fatal: true), DispatcherFault(at: noon.addingTimeInterval(-40), message: "fetch failed", fatal: false)])
    }
}
