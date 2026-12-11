import Foundation
import Testing
@testable import CherryCore

// Step 9, part 4: reminders about what keeps waiting for Sergio. A decision or a stage approval waiting past the first threshold
// gets one Mac notification, then one per repeat interval, never in quiet hours, each threshold scaled by the project's factor.

private func utc() -> Calendar { var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: "UTC")!; return c }
private func newYork() -> Calendar { var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: "America/New_York")!; return c }
/// No quiet hours, so only the thresholds count.
private func always() -> NudgeSettings { var s = NudgeSettings(); s.quietStart = 0; s.quietEnd = 0; return s }
private func item(_ id: String, hours: Double, project: String = "Storefront", now: Date = noon) -> WaitingItem {
    WaitingItem(id: id, project: project, title: "Save the cart", since: now.addingTimeInterval(-hours * 3600))
}
private func book(_ last: [String: Date]) -> NudgeBook { var b = NudgeBook(); b.last = last; return b }
private func ids(_ items: [WaitingItem]) -> [String] { items.map(\.id) }

@Suite struct NudgeTests {
    @Test("defaults: 4 h first, 12 h repeat, quiet 22:00 to 08:00, on") func defaults() {
        let s = NudgeSettings()
        #expect(s.on && s.firstAfterHours == 4 && s.repeatHours == 12 && s.quietStart == 22 * 60 && s.quietEnd == 8 * 60)
    }

    @Test("first nudge only once it has waited the first threshold") func firstThreshold() {
        let due = nudgesDue([item("a", hours: 3.9), item("b", hours: 4), item("c", hours: 30)], settings: always(), factors: [:], book: NudgeBook(), now: noon, calendar: utc())
        #expect(ids(due) == ["b", "c"])
    }

    @Test("after a nudge, the next only once the repeat interval has passed") func repeats() {
        let items = [item("a", hours: 20), item("b", hours: 20)]
        let b = book(["a": noon.addingTimeInterval(-11.9 * 3600), "b": noon.addingTimeInterval(-12 * 3600)])
        #expect(ids(nudgesDue(items, settings: always(), factors: [:], book: b, now: noon, calendar: utc())) == ["b"])
    }

    @Test("an item nudged a moment ago is not nudged again, however long it waited") func notTwice() {
        let b = book(["a": noon.addingTimeInterval(-60)])
        #expect(nudgesDue([item("a", hours: 100)], settings: always(), factors: [:], book: b, now: noon, calendar: utc()).isEmpty)
    }

    @Test("the project's factor scales both thresholds") func factor() {
        let items = [item("urgent", hours: 2, project: "Billing"), item("calm", hours: 6, project: "Docs"), item("plain", hours: 4)]
        let due = nudgesDue(items, settings: always(), factors: ["Billing": 0.5, "Docs": 2], book: NudgeBook(), now: noon, calendar: utc())
        #expect(ids(due) == ["urgent", "plain"]) // Docs waits 8 h
        let b = book(["urgent": noon.addingTimeInterval(-6 * 3600), "calm": noon.addingTimeInterval(-20 * 3600)])
        let again = nudgesDue([item("urgent", hours: 9, project: "Billing"), item("calm", hours: 30, project: "Docs")], settings: always(), factors: ["Billing": 0.5, "Docs": 2],
                              book: b, now: noon, calendar: utc())
        #expect(ids(again) == ["urgent"]) // 6 h ≥ 12 × 0.5; 20 h < 12 × 2
    }

    @Test("a factor out of range is clamped to 0.25…4, a missing or broken one is 1") func clamp() {
        #expect(nudgeFactor(nil) == 1 && nudgeFactor(0) == 0.25 && nudgeFactor(-3) == 0.25 && nudgeFactor(100) == 4 && nudgeFactor(.nan) == 1 && nudgeFactor(0.5) == 0.5)
        // A zero factor must not nudge at once.
        #expect(nudgesDue([item("a", hours: 0.9)], settings: always(), factors: ["Storefront": 0], book: NudgeBook(), now: noon, calendar: utc()).isEmpty)
    }

    @Test("off means nothing") func off() {
        var s = always(); s.on = false
        #expect(nudgesDue([item("a", hours: 50)], settings: s, factors: [:], book: NudgeBook(), now: noon, calendar: utc()).isEmpty)
    }

    @Test("quiet hours across midnight: 22:00 to 08:00") func quietOvernight() {
        let s = NudgeSettings(), cal = utc() // noon is 12:00 UTC
        func at(_ h: Int, _ m: Int = 0) -> Date { cal.date(bySettingHour: h, minute: m, second: 0, of: noon)! }
        for (h, m, quiet) in [(21, 59, false), (22, 0, true), (23, 30, true), (0, 0, true), (7, 59, true), (8, 0, false), (12, 0, false)] {
            let now = at(h, m)
            #expect(isQuietTime(now, settings: s, calendar: cal) == quiet, "\(h):\(m)")
            #expect(nudgesDue([item("a", hours: 5, now: now)], settings: s, factors: [:], book: NudgeBook(), now: now, calendar: cal).isEmpty == quiet, "\(h):\(m)")
        }
    }

    @Test("quiet hours within one day: 13:00 to 14:30; start equal to end means none") func quietDaytime() {
        var s = NudgeSettings(); s.quietStart = 13 * 60; s.quietEnd = 14 * 60 + 30
        let cal = utc()
        func at(_ h: Int, _ m: Int = 0) -> Date { cal.date(bySettingHour: h, minute: m, second: 0, of: noon)! }
        for (h, m, quiet) in [(12, 59, false), (13, 0, true), (14, 29, true), (14, 30, false), (23, 0, false), (3, 0, false)] {
            #expect(isQuietTime(at(h, m), settings: s, calendar: cal) == quiet, "\(h):\(m)")
        }
        s.quietStart = 9 * 60; s.quietEnd = 9 * 60
        #expect(!isQuietTime(at(9), settings: s, calendar: cal) && !isQuietTime(at(3), settings: s, calendar: cal))
    }

    @Test("quiet hours follow the local clock on a daylight-saving day") func quietDST() {
        // 2026-03-08: New York springs forward at 02:00. At 08:30 local only 7.5 hours have passed since midnight.
        let cal = newYork(), day = cal.date(from: DateComponents(year: 2026, month: 3, day: 8, hour: 8, minute: 30))!
        #expect(!isQuietTime(day, settings: NudgeSettings(), calendar: cal))
        #expect(isQuietTime(cal.date(from: DateComponents(year: 2026, month: 3, day: 8, hour: 7, minute: 45))!, settings: NudgeSettings(), calendar: cal))
        // 2026-11-01: falls back at 02:00. At 21:30 local 22.5 hours have passed since midnight.
        #expect(!isQuietTime(cal.date(from: DateComponents(year: 2026, month: 11, day: 1, hour: 21, minute: 30))!, settings: NudgeSettings(), calendar: cal))
        #expect(isQuietTime(cal.date(from: DateComponents(year: 2026, month: 11, day: 1, hour: 22, minute: 5))!, settings: NudgeSettings(), calendar: cal))
    }

    @Test("the book keeps only items still waiting, and records what was nudged") func pruning() {
        var b = book(["a": noon.addingTimeInterval(-3600), "gone": noon.addingTimeInterval(-7200)])
        b = b.pruned(keeping: [item("a", hours: 9), item("b", hours: 9)])
        #expect(b.last == ["a": noon.addingTimeInterval(-3600)])
        b.record([item("b", hours: 9)], at: noon)
        #expect(b.last == ["a": noon.addingTimeInterval(-3600), "b": noon])
        #expect(NudgeBook().pruned(keeping: []).last.isEmpty)
    }

    @Test("the book survives a round trip through nudges.json") func bookFile() throws {
        let b = book(["decision-x@1": noon])
        #expect(try JSONDecoder().decode(NudgeBook.self, from: JSONEncoder().encode(b)) == b)
    }

    @Test("the title says how long it has waited") func title() {
        #expect(nudgeTitle(item("a", hours: 6.7), now: noon) == "Waiting 6 h: Save the cart")
        #expect(nudgeTitle(item("a", hours: 0.75), now: noon) == "Waiting 45 min: Save the cart")
        #expect(nudgeTitle(item("a", hours: 47), now: noon) == "Waiting 47 h: Save the cart")
        #expect(nudgeTitle(item("a", hours: 75), now: noon) == "Waiting 3 days: Save the cart")
    }

    // Review fixes (R2, R3, R5).

    @Test("a decision is known by its ask's own time; while its question can't be read it is not nudged and its entry stays") func unreadAsk() {
        let asked = noon.addingTimeInterval(-6 * 3600)
        let q = TrelloComment(at: asked.addingTimeInterval(3), text: "Dispatcher | Sergio ask: Builder asks: per line or per invoice?\nReply with a comment on this card; I pass it on and resume.")
        let c = card("AAAA1111"), lists = [TrelloList(name: "Needs Sergio", cards: [c])]
        let d = DispatcherData(cards: [c.id: CardState(shortLink: "AAAA1111", phase: .asking, phaseAt: asked, askAt: asked)])
        func decisions(unread: Bool) -> [Decision] {
            buildSnapshot(trello: lists, dispatcher: d, t3: nil, comments: [c.id: [q]], unread: unread ? [c.id] : [], now: noon).decisions
        }
        #expect(decisions(unread: true).count == 1 && waitingDecision(decisions(unread: true)[0]) == nil)
        let read = waitingDecision(decisions(unread: false)[0])
        #expect(read?.id == "decision-\(c.id)@\(Int(q.at.timeIntervalSince1970))" && read?.since == q.at && read?.title == c.name.replacingOccurrences(of: "[Storefront] ", with: ""))
        var book = NudgeBook(), nudged: [Date] = []
        for minute in 0..<(13 * 60) {
            let now = noon.addingTimeInterval(Double(minute) * 60), ds = decisions(unread: minute % 2 == 1)
            let items = ds.compactMap(waitingDecision), holding = ds.filter { $0.ask == nil }.compactMap { $0.card.map { decisionNudgePrefix(card: $0.id) } }
            book = book.pruned(keeping: items, holding: holding, now: now)
            let due = nudgesDue(items, settings: always(), factors: [:], book: book, now: now, calendar: utc())
            book.record(due, at: now)
            if !due.isEmpty { nudged.append(now) }
        }
        #expect(nudged == [noon, noon.addingTimeInterval(12 * 3600)])
    }

    @Test("thresholds never go under half an hour first, an hour between, whatever the settings and factor") func floors() {
        var s = always(); s.firstAfterHours = 0; s.repeatHours = 0
        let factors = ["Storefront": 0.25]
        #expect(nudgesDue([item("a", hours: 0.49)], settings: s, factors: factors, book: NudgeBook(), now: noon, calendar: utc()).isEmpty)
        #expect(nudgesDue([item("a", hours: 0.5)], settings: s, factors: factors, book: NudgeBook(), now: noon, calendar: utc()).count == 1)
        #expect(nudgesDue([item("a", hours: 9)], settings: s, factors: factors, book: book(["a": noon.addingTimeInterval(-59 * 60)]), now: noon, calendar: utc()).isEmpty)
        #expect(nudgesDue([item("a", hours: 9)], settings: s, factors: factors, book: book(["a": noon.addingTimeInterval(-3600)]), now: noon, calendar: utc()).count == 1)
        s.firstAfterHours = -5; s.repeatHours = .nan
        #expect(nudgesDue([item("a", hours: 0.1)], settings: s, factors: [:], book: NudgeBook(), now: noon, calendar: utc()).isEmpty)
        #expect(nudgesDue([item("a", hours: 9)], settings: s, factors: [:], book: book(["a": noon.addingTimeInterval(-60)]), now: noon, calendar: utc()).isEmpty)
        #expect(nudgesDue([item("a", hours: 9)], settings: s, factors: [:], book: book(["a": noon.addingTimeInterval(-13 * 3600)]), now: noon, calendar: utc()).count == 1) // NaN: the default 12 h
        #expect(nudgeFactor(.infinity) == 4 && nudgeFactor(-.infinity) == 0.25)
    }

    @Test("a nudge recorded while the clock was ahead counts as now, so reminders resume one repeat later") func clockBack() {
        var b = book(["a": noon.addingTimeInterval(365 * 86_400)])
        let a = item("a", hours: 100)
        #expect(nudgesDue([a], settings: always(), factors: [:], book: b, now: noon, calendar: utc()).isEmpty)
        b = b.pruned(keeping: [a], now: noon)
        #expect(b.last["a"] == noon)
        let later = noon.addingTimeInterval(12 * 3600)
        #expect(nudgesDue([item("a", hours: 112, now: later)], settings: always(), factors: [:], book: b.pruned(keeping: [a], now: later), now: later, calendar: utc()).count == 1)
        #expect(nudgeTitle(WaitingItem(id: "z", project: "P", title: "t", since: noon.addingTimeInterval(5 * 3600)), now: noon) == "Waiting 0 min: t")
    }
}
