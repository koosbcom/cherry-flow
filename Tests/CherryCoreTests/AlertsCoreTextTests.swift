import Foundation
import Testing
@testable import CherryCore

// CF-225: the notification text CherryCore builds (Watcher.swift, Nudges.swift) goes through coreText's "Alerts" table.
// Hooks are scoped with withCoreText, never CoreText.install, because suites run in parallel.

/// Prefixes every value from the Alerts table with `PT:`, and leaves other tables alone.
private let marked: CoreTextHook = { key, table in table == "Alerts" ? "PT:" + key : key }
private func at(_ seconds: Double) -> Date { noon.addingTimeInterval(seconds) }
private func asking(_ link: String, _ since: Date) -> CardState { CardState(shortLink: link, phase: .asking, phaseAt: since, askAt: since) }

@Suite struct AlertsCoreTextTests {
    /// Two looks: the first sees the questions, the second gives up waiting for their text.
    private func questions(_ links: [String]) -> [Alert] {
        var w = Watcher()
        _ = w.look(Sighting(now: noon, awakeSince: ago(60), dispatcher: DispatcherData(cards: [:], readiness: [:]), stateSaved: noon))
        let data = DispatcherData(cards: Dictionary(uniqueKeysWithValues: links.map { ("id-\($0)", asking($0, at(5))) }), readiness: [:])
        _ = w.look(Sighting(now: at(10), awakeSince: ago(60), dispatcher: data, stateSaved: at(10)))
        return w.look(Sighting(now: at(120), awakeSince: ago(60), dispatcher: data, stateSaved: at(120))).show
    }

    @Test("CF-225 a question without its text") func oneQuestion() {
        let shown = withCoreText(marked) { questions(["A"]) }
        #expect(shown.count == 1)
        #expect(shown.first?.title == "PT:A task needs you")
        #expect(shown.first?.body == "PT:Open Cherry Flow to see what it needs.")
    }

    @Test("CF-225 many new decisions at once") func manyQuestions() {
        let shown = withCoreText(marked) { questions(["A", "B", "C", "D"]) }
        #expect(shown.count == 1)
        #expect(shown.first?.title == "PT:4 new decisions")
        #expect(shown.first?.body.hasPrefix("PT:") == true)
    }

    @Test("CF-225 an access list keeps its question as data under a translated title") func access() {
        let data = DispatcherData(cards: [:], readiness: [:])
        let text = "these cards wait in To Do for access that does not exist on this Mac yet:\n- A task: a key"
        let lists = [CardList(name: "Needs Sergio", cards: [card("X", "[Storefront] Task X")])]
        func board(_ comments: [String: [CardComment]]) -> BoardSnapshot { buildSnapshot(boardLists: lists, dispatcher: data, t3: nil, comments: comments, now: at(300)) }
        let shown: [Alert] = withCoreText(marked) {
            var w = Watcher()
            _ = w.look(Sighting(now: at(300), awakeSince: ago(60), dispatcher: data, stateSaved: at(300), board: board([:])))
            let asked = ["id-X": [CardComment(at: at(299), text: "Dispatcher | Sergio ask: \(text)")]]
            return w.look(Sighting(now: at(300), awakeSince: ago(60), dispatcher: data, stateSaved: at(300), board: board(asked))).show
        }
        #expect(shown.map(\.title) == ["PT:Access is missing"])
        #expect(shown.first?.body.hasPrefix("PT:") == false) // the board's own words
    }

    @Test("CF-225 a stuck agent: the reason is data inside the translated body") func stuck() {
        let lists = [CardList(name: "Building", cards: [card("NEW", "[Storefront] Slow one")])]
        func data(_ since: Date) -> DispatcherData { DispatcherData(cards: ["id-NEW": CardState(shortLink: "NEW", phase: .building, phaseAt: since, builder: "t-NEW")], readiness: [:]) }
        let t3 = T3Activity([T3Thread(id: "t-NEW", updatedAt: ago(20), active: true)])
        let shown: [Alert] = withCoreText(marked) {
            var w = Watcher()
            let start = data(ago(20))
            _ = w.look(Sighting(now: noon, awakeSince: ago(600), dispatcher: start, stateSaved: noon, board: buildSnapshot(boardLists: lists, dispatcher: start, t3: t3, comments: [:], now: noon)))
            let later = at(11 * 60)
            return w.look(Sighting(now: later, awakeSince: ago(600), dispatcher: start, stateSaved: later, board: buildSnapshot(boardLists: lists, dispatcher: start, t3: t3, comments: [:], now: later))).show
        }
        #expect(shown.map(\.kind) == [.stuck])
        #expect(shown.first?.body.hasPrefix("PT:Stuck: ") == true && shown.first?.body.contains("31 min") == true)
    }

    @Test("CF-225 the dispatcher: crashes, failing rounds and silence") func dispatcher() {
        func fault(_ minutes: Double, fatal: Bool) -> DispatcherFault { DispatcherFault(at: ago(minutes), message: "fetch failed", fatal: fatal) }
        let cases: [(faults: [DispatcherFault], saved: Date)] = [
            ((1...3).map { fault(Double($0), fatal: true) }, noon),
            ((1...10).map { fault(Double($0) / 2, fatal: false) }, noon),
            ([], ago(5)),
        ]
        for c in cases {
            let shown: [Alert] = withCoreText(marked) {
                var w = Watcher()
                return w.look(Sighting(now: noon, awakeSince: ago(60), stateSaved: c.saved, faults: c.faults)).show
            }
            #expect(shown.count == 1)
            #expect(shown.first?.title == "PT:The dispatcher is not working")
            #expect(shown.first?.body.hasPrefix("PT:It ") == true, "\(shown.first?.body ?? "")")
        }
    }

    @Test("CF-225 a disk that is almost full") func disk() {
        let shown: [Alert] = withCoreText(marked) {
            var w = Watcher()
            return w.look(Sighting(now: noon, awakeSince: ago(60), stateSaved: noon, freeBytes: 5_000_000_000)).show
        }
        #expect(shown.first?.title == "PT:Your disk is almost full")
        #expect(shown.first?.body == "PT:5 GB left. The dispatcher crashes when there is no space.")
    }

    @Test("CF-225 nudge titles in minutes, hours and days keep the task's title as data") func nudgeTitles() {
        let titles = withCoreText(marked) {
            [0.75, 6.7, 75].map { nudgeTitle(WaitingItem(id: "a", project: "P", title: "Save the cart", since: noon.addingTimeInterval(-$0 * 3600)), now: noon) }
        }
        #expect(titles == ["PT:Waiting 45 min: Save the cart", "PT:Waiting 6 h: Save the cart", "PT:Waiting 3 days: Save the cart"])
    }

    @Test("CF-225 numbers in alerts and nudges follow the user's locale") func locale() {
        let pt = Locale(identifier: "pt_BR")
        let item = WaitingItem(id: "a", project: "P", title: "Save the cart", since: noon.addingTimeInterval(-1000 * 86_400))
        #expect(withCoreText(marked) { nudgeTitle(item, now: noon, locale: pt) } == "PT:Waiting 1.000 days: Save the cart")
        #expect(nudgeTitle(item, now: noon, locale: Locale(identifier: "en_US")) == "Waiting 1,000 days: Save the cart")
        var w = Watcher()
        let shown = withCoreText(marked) { w.look(Sighting(now: noon, awakeSince: ago(60), stateSaved: noon, freeBytes: 1_900_000_000, locale: pt)).show }
        #expect(shown.first?.body == "PT:1 GB left. The dispatcher crashes when there is no space.")
    }

    @Test("CF-225 a saved warning reads in the language shown after a restart, and is not announced again") func restoredWarnings() throws {
        var w = Watcher()
        let low = Sighting(now: noon, awakeSince: ago(60), stateSaved: ago(5), freeBytes: 5_000_000_000)
        let first = withCoreText(marked) { w.look(low).show }
        #expect(first.count == 2 && w.dispatcherProblem?.hasPrefix("It has not done anything") == true)
        let saved = try withCoreText(marked) { try JSONEncoder().encode(w) }
        var back = try JSONDecoder().decode(Watcher.self, from: saved)
        #expect(back.dispatcherProblem == "It has not done anything for 5 minutes, so no task moves.")
        #expect(back.diskProblem == "5 GB left. The dispatcher crashes when there is no space.")
        #expect(withCoreText(marked) { back.dispatcherProblem }?.hasPrefix("PT:") == true)
        // Asleep meanwhile: the dispatcher check returns early and keeps what was saved.
        #expect(back.look(Sighting(now: noon, awakeSince: noon, stateSaved: ago(5), freeBytes: 5_000_000_000)).show.isEmpty)
        #expect(back.dispatcherProblem?.hasPrefix("It has not") == true)
    }

    @Test("CF-225 warnings saved as English text by the earlier version still count as announced") func legacyState() throws {
        let json = #"{"waiting":{},"dispatcherProblem":"It crashed 3 times in 10 minutes: ENOSPC: full","diskProblem":"4 GB left. The dispatcher crashes when there is no space."}"#
        var w = try JSONDecoder().decode(Watcher.self, from: Data(json.utf8))
        #expect(withCoreText(marked) { w.dispatcherProblem } == "PT:It crashed 3 times in 10 minutes: ENOSPC: full")
        #expect(withCoreText(marked) { w.diskProblem } == "PT:4 GB left. The dispatcher crashes when there is no space.")
        let faults = (1...3).map { DispatcherFault(at: ago(Double($0)), message: "ENOSPC: full", fatal: true) }
        let again = w.look(Sighting(now: noon, awakeSince: ago(60), stateSaved: noon, faults: faults, freeBytes: 4_000_000_000))
        #expect(again.show.isEmpty) // both were announced before the update
        let odd = try JSONDecoder().decode(Watcher.self, from: Data(#"{"waiting":{},"dispatcherProblem":"Something else"}"#.utf8))
        #expect(odd.dispatcherProblem == "Something else")
    }
}
