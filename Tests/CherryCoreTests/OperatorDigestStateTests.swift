import Foundation
import Testing
@testable import CherryCore

// CF-646: the daily 18:00 Operator summary goes out once per mark, decided on the app's tick.
@Suite struct OperatorDigestStateTests {
    static let zone = "Europe/Lisbon"
    static var cal: Calendar { OperatorStatsTests.calendar(zone) }
    static func local(_ d: Int, _ h: Int, _ m: Int = 0) -> Date { OperatorStatsTests.local(zone, 2026, 12, d, h, m) }
    static func run(_ id: String, _ at: Date, _ outcome: OperatorOutcome = .answered) -> OperatorRun {
        OperatorStatsTests.run(id, at, outcome)
    }

    /// A state file under a fresh temporary folder, removed after the test.
    static func withStateURL(_ body: (URL) throws -> Void) throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("operator-digest-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try body(dir.appendingPathComponent("operator/digest.json"))
    }

    @Test("digest sends once per 18:00 mark")
    func sendsOncePerMark() throws {
        try Self.withStateURL { (url: URL) throws in
            let runs = [Self.run("a", Self.local(28, 10)), Self.run("b", Self.local(28, 11), .escalated),
                        Self.run("c", Self.local(28, 12), .timedOut)]
            let first = try operatorDigestTick(runs: runs, ruleOn: true, stateURL: url, now: Self.local(28, 18, 5), calendar: Self.cal)
            #expect(first?.digest == OperatorDigest(answered: 1, escalated: 1, timedOut: 1))
            #expect(first?.mark == Self.local(28, 18))
            // The mark is on disk before the notification is asked for.
            #expect(OperatorDigestState.load(url: url).lastSent == Self.local(28, 18))
            for later in [Self.local(28, 18, 6), Self.local(28, 23, 59), Self.local(29, 17, 59)] {
                #expect(try operatorDigestTick(runs: runs, ruleOn: true, stateURL: url, now: later, calendar: Self.cal) == nil)
            }
            // A restart reads the same file, so it sends nothing again either.
            let reread = OperatorDigestState.load(url: url)
            #expect(operatorDigestDue(lastSent: reread.lastSent, now: Self.local(28, 20), calendar: Self.cal) == nil)
            // The next day's mark sends the next day's runs only.
            let next = try operatorDigestTick(runs: runs + [Self.run("d", Self.local(29, 9))], ruleOn: true, stateURL: url,
                                              now: Self.local(29, 18), calendar: Self.cal)
            #expect(next?.digest == OperatorDigest(answered: 1, escalated: 0, timedOut: 0))
        }
    }

    @Test("a Mac asleep at 18:00 gets the summary on the next tick, the next morning included")
    func catchesUp() throws {
        try Self.withStateURL { (url: URL) throws in
            try OperatorDigestState(lastSent: Self.local(27, 18)).save(url: url)
            let runs = [Self.run("a", Self.local(28, 15))]
            let sent = try operatorDigestTick(runs: runs, ruleOn: true, stateURL: url, now: Self.local(29, 8), calendar: Self.cal)
            #expect(sent?.mark == Self.local(28, 18))
            #expect(sent?.digest.answered == 1)
            #expect(try operatorDigestTick(runs: runs, ruleOn: true, stateURL: url, now: Self.local(29, 9), calendar: Self.cal) == nil)
        }
    }

    @Test("F1 a summary after days closed covers every run since the last mark sent")
    func catchesUpSeveralDays() throws {
        try Self.withStateURL { (url: URL) throws in
            try OperatorDigestState(lastSent: Self.local(25, 18)).save(url: url)
            let runs = [Self.run("old", Self.local(25, 17)), Self.run("a", Self.local(26, 10)),
                        Self.run("b", Self.local(27, 10), .escalated), Self.run("c", Self.local(28, 10), .timedOut)]
            let sent = try operatorDigestTick(runs: runs, ruleOn: true, stateURL: url, now: Self.local(28, 19), calendar: Self.cal)
            #expect(sent?.digest == OperatorDigest(answered: 1, escalated: 1, timedOut: 1))
        }
    }

    @Test("F2 a time zone change on the same local date sends nothing again")
    func zoneChangeSameDate() throws {
        try Self.withStateURL { (url: URL) throws in
            let east = OperatorStatsTests.calendar("America/New_York"), central = OperatorStatsTests.calendar("America/Chicago")
            let runs = [Self.run("a", OperatorStatsTests.local("America/New_York", 2026, 12, 28, 10))]
            let first = try operatorDigestTick(runs: runs, ruleOn: true, stateURL: url,
                                               now: OperatorStatsTests.local("America/New_York", 2026, 12, 28, 18), calendar: east)
            #expect(first?.id == "operator-digest-2026-12-28")
            let late = runs + [Self.run("b", OperatorStatsTests.local("America/Chicago", 2026, 12, 28, 17, 30))]
            #expect(try operatorDigestTick(runs: late, ruleOn: true, stateURL: url,
                                           now: OperatorStatsTests.local("America/Chicago", 2026, 12, 28, 18), calendar: central) == nil)
            // The next local day still sends, and picks up the run after the last mark sent.
            let next = try operatorDigestTick(runs: late, ruleOn: true, stateURL: url,
                                              now: OperatorStatsTests.local("America/Chicago", 2026, 12, 29, 18), calendar: central)
            #expect(next?.id == "operator-digest-2026-12-29")
            #expect(next?.digest.answered == 1)
        }
    }

    @Test("F2 a state file from before lastDate still blocks its own mark")
    func oldStateFile() throws {
        try Self.withStateURL { (url: URL) throws in
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(#"{"lastSent":"2026-12-28T18:00:00Z"}"#.utf8).write(to: url)
            #expect(OperatorDigestState.load(url: url).lastSent != nil)
            #expect(try operatorDigestTick(runs: [Self.run("a", Self.local(28, 10))], ruleOn: true, stateURL: url,
                                           now: Self.local(28, 19), calendar: Self.cal) == nil)
        }
    }

    @Test("F2 a legacy file with only lastSent still blocks the same local date after a time zone change")
    func legacyZoneChange() throws {
        try Self.withStateURL { (url: URL) throws in
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            // 2026-12-28 18:00 in New York, written before lastDate existed.
            try Data(#"{"lastSent":"2026-12-28T23:00:00Z"}"#.utf8).write(to: url)
            let central = OperatorStatsTests.calendar("America/Chicago")
            let runs = [Self.run("b", OperatorStatsTests.local("America/Chicago", 2026, 12, 28, 17, 30))]
            #expect(try operatorDigestTick(runs: runs, ruleOn: true, stateURL: url,
                                           now: OperatorStatsTests.local("America/Chicago", 2026, 12, 28, 18), calendar: central) == nil)
            let next = try operatorDigestTick(runs: runs, ruleOn: true, stateURL: url,
                                              now: OperatorStatsTests.local("America/Chicago", 2026, 12, 29, 18), calendar: central)
            #expect(next?.id == "operator-digest-2026-12-29")
            #expect(next?.digest.answered == 1)
        }
    }

    @Test("F4 a stored date that is malformed, or has no lastSent, counts as never sent")
    func malformedDate() throws {
        try Self.withStateURL { (url: URL) throws in
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            for broken in [#"{"lastDate":"garbage"}"#, #"{"lastDate":"2026-12-28"}"#, #"{"lastDate":"9999-99-99"}"#,
                           #"{"lastSent":"2026-12-27T18:00:00Z","lastDate":"garbage"}"#,
                           #"{"lastSent":"2026-12-27T18:00:00Z","lastDate":"2026-13-45"}"#] {
                try Data(broken.utf8).write(to: url)
                #expect(OperatorDigestState.load(url: url) == OperatorDigestState(), "\(broken)")
                let sent = try operatorDigestTick(runs: [Self.run("a", Self.local(28, 10))], ruleOn: true, stateURL: url,
                                                  now: Self.local(28, 19), calendar: Self.cal)
                #expect(sent?.id == "operator-digest-2026-12-28", "\(broken)")
            }
        }
    }

    @Test("F5 the stored day and the id use Gregorian dates whatever the Mac's calendar")
    func gregorianDay() throws {
        var buddhist = Calendar(identifier: .buddhist)
        buddhist.timeZone = TimeZone(identifier: Self.zone)!
        #expect(operatorDigestNotificationID(mark: Self.local(28, 18), calendar: buddhist) == "operator-digest-2026-12-28")
        try Self.withStateURL { (url: URL) throws in
            let runs = [Self.run("a", Self.local(28, 10)), Self.run("b", Self.local(29, 10))]
            let first = try operatorDigestTick(runs: runs, ruleOn: true, stateURL: url, now: Self.local(28, 19), calendar: buddhist)
            #expect(first?.id == "operator-digest-2026-12-28")
            #expect(OperatorDigestState.load(url: url).lastDate == "2026-12-28")
            let next = try operatorDigestTick(runs: runs, ruleOn: true, stateURL: url, now: Self.local(29, 19), calendar: Self.cal)
            #expect(next?.id == "operator-digest-2026-12-29")
        }
    }

    @Test("no summary and no mark saved when the rule is off or there were no runs")
    func nothingToSay() throws {
        try Self.withStateURL { (url: URL) throws in
            let runs = [Self.run("a", Self.local(28, 10))]
            #expect(try operatorDigestTick(runs: runs, ruleOn: false, stateURL: url, now: Self.local(28, 19), calendar: Self.cal) == nil)
            #expect(try operatorDigestTick(runs: [], ruleOn: true, stateURL: url, now: Self.local(28, 19), calendar: Self.cal) == nil)
            #expect(!FileManager.default.fileExists(atPath: url.path))
            // A run the dispatcher appends late, timed before the mark, still makes that mark's summary.
            #expect(try operatorDigestTick(runs: runs, ruleOn: true, stateURL: url, now: Self.local(28, 19), calendar: Self.cal) != nil)
        }
    }

    @Test("missing or broken digest state counts as never sent")
    func missingOrBroken() throws {
        try Self.withStateURL { (url: URL) throws in
            #expect(OperatorDigestState.load(url: url) == OperatorDigestState())
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            for broken in ["", "{", "not json", #"{"lastSent":"yesterday"}"#, "[]"] {
                try Data(broken.utf8).write(to: url)
                #expect(OperatorDigestState.load(url: url).lastSent == nil)
            }
            try Data("{".utf8).write(to: url)
            let sent = try operatorDigestTick(runs: [Self.run("a", Self.local(28, 10))], ruleOn: true, stateURL: url,
                                              now: Self.local(28, 18), calendar: Self.cal)
            #expect(sent?.mark == Self.local(28, 18))
            #expect(OperatorDigestState.load(url: url).lastSent == Self.local(28, 18))
        }
    }

    @Test("a state that cannot be saved sends nothing, so a restart can never repeat it")
    func saveFails() throws {
        try Self.withStateURL { (url: URL) throws in
            // A file where the folder should be makes the save fail.
            let parent = url.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: parent.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("x".utf8).write(to: parent)
            #expect(throws: (any Error).self) {
                try operatorDigestTick(runs: [Self.run("a", Self.local(28, 10))], ruleOn: true, stateURL: url,
                                       now: Self.local(28, 18), calendar: Self.cal)
            }
        }
    }

    @Test("digest notification id is stable per mark")
    func stableID() {
        let mark = Self.local(28, 18)
        let id = operatorDigestNotificationID(mark: mark, calendar: Self.cal)
        #expect(id == "operator-digest-2026-12-28")
        #expect(operatorDigestNotificationID(mark: mark, calendar: Self.cal) == id)
        let morning = operatorDigestMark(now: Self.local(29, 8), calendar: Self.cal)!
        #expect(operatorDigestNotificationID(mark: morning, calendar: Self.cal) == id)
        #expect(operatorDigestNotificationID(mark: Self.local(29, 18), calendar: Self.cal) != id)
        // Late in the day in São Paulo is already the next day in UTC; the id follows the Mac's own zone.
        let sp = OperatorStatsTests.calendar("America/Sao_Paulo")
        let spMark = OperatorStatsTests.local("America/Sao_Paulo", 2026, 12, 28, 18)
        #expect(operatorDigestNotificationID(mark: spMark, calendar: sp) == "operator-digest-2026-12-28")
    }

    @Test("the summary's text has en and pt-BR in the Operator table")
    func localized() throws {
        let url = packageRoot.appendingPathComponent("Sources/CherryFlow/Resources/Operator.xcstrings")
        let root = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        let strings = root?["strings"] as? [String: Any] ?? [:]
        for key in ["Operator summary", "%lld answered, %lld brought to you, %lld timed out."] {
            let locs = (strings[key] as? [String: Any])?["localizations"] as? [String: Any] ?? [:]
            for lang in ["en", "pt-BR"] {
                let unit = (locs[lang] as? [String: Any])?["stringUnit"] as? [String: Any]
                #expect(unit?["state"] as? String == "translated", "\(key) \(lang)")
                #expect((unit?["value"] as? String)?.isEmpty == false, "\(key) \(lang)")
            }
        }
    }
}
