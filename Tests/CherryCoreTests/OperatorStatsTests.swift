import Foundation
import Testing
@testable import CherryCore

// CF-640: the Operator's 14-day share, its 90-day history and the daily 18:00 summary.
@Suite struct OperatorStatsTests {
    static let day: TimeInterval = 24 * 60 * 60

    static func run(_ id: String, _ at: Date, _ outcome: OperatorOutcome = .answered) -> OperatorRun {
        OperatorRun(id: id, card: "CF-9001", project: "Storefront", at: at, question: "Which helper?", outcome: outcome)
    }

    static func calendar(_ zone: String) -> Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: zone)!
        return cal
    }

    /// A local time in `zone`.
    static func local(_ zone: String, _ y: Int, _ m: Int, _ d: Int, _ h: Int, _ min: Int = 0, _ s: Int = 0) -> Date {
        calendar(zone).date(from: DateComponents(year: y, month: m, day: d, hour: h, minute: min, second: s))!
    }

    // MARK: share

    @Test("share 14-day edge: exactly 14 days before is in, 14 days and 1 s is out")
    func shareEdge() {
        let edge = noon.addingTimeInterval(-14 * Self.day)
        #expect(operatorShare([Self.run("a", edge)], now: noon) == OperatorShare(answered: 1, received: 1))
        #expect(operatorShare([Self.run("a", edge.addingTimeInterval(-1))], now: noon).received == 0)
        #expect(operatorShare([Self.run("a", noon)], now: noon).received == 1)
        #expect(operatorShare([Self.run("a", noon.addingTimeInterval(1))], now: noon).received == 0)
    }

    @Test("empty share: no runs in the window gives percent nil, not 0")
    func emptyShare() {
        #expect(operatorShare([], now: noon).percent == nil)
        let old = operatorShare([Self.run("a", noon.addingTimeInterval(-15 * Self.day))], now: noon)
        #expect(old.received == 0)
        #expect(old.percent == nil)
        #expect(operatorShare([Self.run("a", noon, .escalated)], now: noon).percent == 0)
    }

    @Test("share counts every outcome as received and only answered as answered")
    func shareDenominator() {
        let runs = [Self.run("a", ago(10)), Self.run("b", ago(20), .escalated), Self.run("c", ago(30), .timedOut),
                    Self.run("d", ago(40), .failed)]
        let share = operatorShare(runs, now: noon)
        #expect(share == OperatorShare(answered: 1, received: 4))
        #expect(share.percent == 25)
    }

    @Test("a later line for the same run supersedes the earlier one and counts once")
    func superseded() {
        let runs = [Self.run("a", ago(30), .timedOut), Self.run("a", ago(30), .answered)]
        #expect(operatorShare(runs, now: noon) == OperatorShare(answered: 1, received: 1))
        #expect(operatorHistory(runs, now: noon).map(\.outcome) == [.answered])
        #expect(operatorDigest(runs, since: ago(60), now: noon) == OperatorDigest(answered: 1, escalated: 0, timedOut: 0))
    }

    // MARK: history

    @Test("history 90-day edge: exactly 90 days before is kept, 90 days and 1 s is not; newest first")
    func historyEdge() {
        let edge = noon.addingTimeInterval(-90 * Self.day)
        let runs = [Self.run("edge", edge), Self.run("out", edge.addingTimeInterval(-1)), Self.run("new", ago(1)),
                    Self.run("mid", ago(60 * 24 * 30))]
        #expect(operatorHistory(runs, now: noon).map(\.id) == ["new", "mid", "edge"])
        #expect(operatorHistory([], now: noon).isEmpty)
    }

    // MARK: digest due

    static let lisbon = "Europe/Lisbon"

    @Test("digest 17:59 is not due, 18:00 is")
    func digestAtSix() {
        let cal = Self.calendar(Self.lisbon)
        let yesterday = Self.local(Self.lisbon, 2026, 12, 27, 18)
        #expect(operatorDigestDue(lastSent: yesterday, now: Self.local(Self.lisbon, 2026, 12, 28, 17, 59), calendar: cal) == nil)
        #expect(operatorDigestDue(lastSent: yesterday, now: Self.local(Self.lisbon, 2026, 12, 28, 17, 59, 59), calendar: cal) == nil)
        let six = Self.local(Self.lisbon, 2026, 12, 28, 18)
        #expect(operatorDigestDue(lastSent: yesterday, now: six, calendar: cal) == six)
    }

    @Test("digest once: after it is saved at 18:00, 23:00 is not due")
    func digestOnce() {
        let cal = Self.calendar(Self.lisbon)
        let six = Self.local(Self.lisbon, 2026, 12, 28, 18)
        #expect(operatorDigestDue(lastSent: six, now: six, calendar: cal) == nil)
        #expect(operatorDigestDue(lastSent: six, now: Self.local(Self.lisbon, 2026, 12, 28, 23), calendar: cal) == nil)
        #expect(operatorDigestDue(lastSent: six, now: Self.local(Self.lisbon, 2026, 12, 29, 9), calendar: cal) == nil)
    }

    @Test("digest next morning: opened at 09:00 with no summary yesterday is due with yesterday's mark")
    func digestNextMorning() {
        let cal = Self.calendar(Self.lisbon)
        let dayBefore = Self.local(Self.lisbon, 2026, 12, 27, 18)
        let yesterday = Self.local(Self.lisbon, 2026, 12, 28, 18)
        let morning = Self.local(Self.lisbon, 2026, 12, 29, 9)
        #expect(operatorDigestDue(lastSent: dayBefore, now: morning, calendar: cal) == yesterday)
        #expect(operatorDigestDue(lastSent: nil, now: morning, calendar: cal) == yesterday)
        // Saved, it is not due again until today's 18:00.
        #expect(operatorDigestDue(lastSent: yesterday, now: morning, calendar: cal) == nil)
    }

    /// Walks a whole local day minute by minute, sending each due summary, and returns the marks sent that day.
    static func marks(on y: Int, _ m: Int, _ d: Int, zone: String) -> [Date] {
        let cal = calendar(zone)
        let start = cal.startOfDay(for: local(zone, y, m, d, 12))
        let end = cal.date(byAdding: .day, value: 1, to: start)!
        var lastSent = operatorDigestMark(now: start, calendar: cal)
        var sent: [Date] = []
        var now = start
        while now < end {
            if let due = operatorDigestDue(lastSent: lastSent, now: now, calendar: cal) {
                sent.append(due)
                lastSent = due
            }
            now = now.addingTimeInterval(60)
        }
        return sent
    }

    @Test("digest DST: in Europe/Lisbon each change day gives exactly one mark, at local 18:00",
          arguments: [(2026, 3, 29), (2026, 10, 25)])
    func digestDST(_ date: (Int, Int, Int)) {
        let zone = TimeZone(identifier: Self.lisbon)!
        let noonThatDay = Self.local(Self.lisbon, date.0, date.1, date.2, 12)
        let dayBefore = noonThatDay.addingTimeInterval(-Self.day)
        // The test day really is a change day.
        #expect(zone.secondsFromGMT(for: noonThatDay) != zone.secondsFromGMT(for: dayBefore))
        let sent = Self.marks(on: date.0, date.1, date.2, zone: Self.lisbon)
        #expect(sent == [Self.local(Self.lisbon, date.0, date.1, date.2, 18)])
    }

    @Test("digest follows the calendar's time zone")
    func digestZone() {
        let now = Date(timeIntervalSince1970: 1_798_480_800) // 2026-12-28 18:00 UTC
        #expect(operatorDigestDue(lastSent: nil, now: now, calendar: Self.calendar("UTC")) == now)
        // 15:00 in São Paulo: the mark is yesterday's 18:00 there.
        #expect(operatorDigestDue(lastSent: nil, now: now, calendar: Self.calendar("America/Sao_Paulo"))
            == Self.local("America/Sao_Paulo", 2026, 12, 27, 18))
    }

    // MARK: digest content

    @Test("empty digest: no runs since the last summary gives nil")
    func emptyDigest() {
        #expect(operatorDigest([], since: ago(60), now: noon) == nil)
        #expect(operatorDigest([Self.run("a", ago(120))], since: ago(60), now: noon) == nil)
        // A run exactly at the previous mark belongs to the previous summary.
        #expect(operatorDigest([Self.run("a", ago(60))], since: ago(60), now: noon) == nil)
        #expect(operatorDigest([Self.run("a", noon.addingTimeInterval(1))], since: ago(60), now: noon) == nil)
    }

    @Test("digest counts answered, escalated and timed out since the last summary, and only those three")
    func digestCounts() {
        let runs = [Self.run("a", ago(1)), Self.run("b", ago(2)), Self.run("c", ago(3), .escalated),
                    Self.run("d", ago(4), .timedOut), Self.run("e", noon), Self.run("old", ago(61), .escalated),
                    Self.run("f", ago(5), .failed)]
        let digest = operatorDigest(runs, since: ago(60), now: noon)
        #expect(digest == OperatorDigest(answered: 3, escalated: 1, timedOut: 1))
        #expect(digest?.title == "Operator summary")
        #expect(digest?.body == "3 answered, 1 brought to you, 1 timed out.")
        // A failed run still counts as received in the 14-day share.
        #expect(operatorShare(runs, now: noon) == OperatorShare(answered: 3, received: 7))
    }

    @Test("digest title never says today, so a summary caught up the next morning reads right")
    func digestTitleNotToday() {
        let digest = OperatorDigest(answered: 1, escalated: 0, timedOut: 0)
        #expect(!digest.title.lowercased().contains("today"))
        let pt = withCoreText({ key, table in table == "Operator" && key == "Operator summary" ? "Resumo do Operator" : key }) {
            digest.title
        }
        #expect(pt == "Resumo do Operator")
    }

    @Test("digest text goes through the Operator table")
    func digestTranslated() {
        let digest = OperatorDigest(answered: 2, escalated: 1, timedOut: 0)
        let pt: [String: String] = [
            "Operator summary": "Resumo do Operator",
            "%lld answered, %lld brought to you, %lld timed out.": "%lld respondidas, %lld trazidas para você, %lld vencidas.",
        ]
        let (title, body) = withCoreText({ key, table in table == "Operator" ? pt[key] ?? key : key }) {
            (digest.title, digest.body)
        }
        #expect(title == "Resumo do Operator")
        #expect(body == "2 respondidas, 1 trazidas para você, 0 vencidas.")
    }

    @Test("the Operator table carries probe and every coreText key of OperatorStats.swift")
    func tableKeys() throws {
        let url = packageRoot.appendingPathComponent("Sources/CherryFlow/Resources/Operator.xcstrings")
        let root = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        let keys = Set((root?["strings"] as? [String: Any] ?? [:]).keys)
        #expect(keys.contains("probe"))
        let text = try sourceLines("Sources/CherryCore/OperatorStats.swift").joined(separator: "\n")
        let asked = text.matches(of: /coreText\(\s*"((?:[^"\\]|\\.)*)",\s*table: "Operator"/).map { String($0.1) }
        #expect(asked.count == 2)
        #expect(asked.filter { !keys.contains($0) } == [])
    }
}
