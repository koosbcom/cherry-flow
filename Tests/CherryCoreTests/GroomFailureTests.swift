import Foundation
import Testing
@testable import CherryCore

// CF-594: a To Do card whose groomer failed to start says so, with the next try, instead of "Getting ready". Every sample is invented.
@Suite struct GroomFailureTests {
    private func cf(_ n: Int, dependsOn: Int? = nil) -> BoardCard {
        BoardCard(id: "CF-\(n)", shortLink: "CF-\(n)", name: "[Storefront] Task \(n)",
                   desc: "Repo: acme/shop\nDepends on: \(dependsOn.map { "D1 CF-\($0)" } ?? "none")", labels: [], lastActivity: noon)
    }

    private func state(_ groom: String) -> Data { json(#"{"cards":{},"groom":\#(groom)}"#) }
    private func ms(_ date: Date) -> Int { Int(date.timeIntervalSince1970 * 1000) }
    private func failedLine(_ card: String, _ why: String, at: Date = ago(30)) -> String {
        #"{"t":"\#(ISO8601DateFormatter().string(from: at))","card":"\#(card)","error":"groom: \#(why)"}"#
    }
    private func retry(_ failedAt: Date) -> String {
        "Preparation failed. Retrying at \(failedAt.addingTimeInterval(3600).formatted(date: .omitted, time: .shortened))."
    }

    private func board(_ lists: [ListKind: [BoardCard]], groom: String = "{}", log: Data? = Data(), now: Date = noon) throws -> BoardSnapshot {
        var data = DispatcherData()
        data.groomFailures = try loadGroomFailures(state(groom))
        data.readEvents(log)
        return buildSnapshot(boardLists: lists.map { CardList(name: $0.key.rawValue, cards: $0.value) }, dispatcher: data, t3: nil, now: now)
    }
    private func task(_ s: BoardSnapshot, _ id: String) throws -> TaskItem { try #require(s.tasks.first { $0.id == id }) }

    @Test("AC1 a To Do card that failed under an hour ago shows the failure and the next try")
    func showsFailure() throws {
        let s = try board([.toDo: [cf(1)]], groom: #"{"CF-1":{"failedAt":\#(ms(ago(40)))}}"#)
        let t = try task(s, "CF-1")
        #expect(t.status == retry(ago(40)))
        #expect(t.stuck == retry(ago(40)))
        #expect(t.status != "Getting ready")
        #expect(!t.running)
    }

    @Test("AC2 the card detail shows the reason from the event log, the last groom line winning")
    func showsReason() throws {
        let log = json([failedLine("CF-1", "older reason", at: ago(200)),
                        #"{"t":"2026-12-08T11:30:00Z","card":"CF-1","note":"waiting on CF-9 (To Do)"}"#,
                        failedLine("CF-2", "someone else"),
                        failedLine("CF-1", "spawn t3ctl ENOENT")].joined(separator: "\n") + "\n")
        let s = try board([.toDo: [cf(1)]], groom: #"{"CF-1":{"failedAt":\#(ms(ago(30)))}}"#, log: log)
        #expect(try task(s, "CF-1").groomFailureReason == "spawn t3ctl ENOENT")
    }

    @Test("AC2 without a reason the card shows only the failure and the time")
    func noReason() throws {
        let s = try board([.toDo: [cf(1)]], groom: #"{"CF-1":{"failedAt":\#(ms(ago(30)))}}"#)
        let t = try task(s, "CF-1")
        #expect(t.groomFailureReason == nil)
        #expect(t.stuck == retry(ago(30)))
    }

    @Test("AC3 the Overview counts the card among stuck tasks")
    func countsAsStuck() throws {
        let s = try board([.toDo: [cf(1), cf(2)]], groom: #"{"CF-1":{"failedAt":\#(ms(ago(10)))}}"#)
        #expect(s.stuck().map(\.id) == ["CF-1"])
        #expect(s.stuck(project: "Storefront").count == 1)
    }

    @Test("AC4 the warning goes once the hour is up")
    func expires() throws {
        let s = try board([.toDo: [cf(1)]], groom: #"{"CF-1":{"failedAt":\#(ms(ago(61)))}}"#)
        #expect(try task(s, "CF-1").status == "Getting ready")
        #expect(s.stuck().isEmpty)
    }

    @Test("AC4 the snapshot is rebuilt when the hour runs out")
    func refreshesAtRetry() throws {
        var data = DispatcherData()
        data.groomFailures = try loadGroomFailures(state(#"{"CF-1":{"failedAt":\#(ms(ago(50)))}}"#))
        var clock = BoardRefreshClock(now: noon)
        _ = buildSnapshot(boardLists: [CardList(name: "To Do", cards: [cf(1)])], dispatcher: data, t3: nil, comments: [:], unread: [], repos: nil,
                          features: [:], resolvedCards: [], clock: &clock)
        #expect(clock.nextChange == ago(50).addingTimeInterval(3600))
    }

    @Test("AC4 the warning goes when failedAt leaves the state or the groomer is deciding")
    func clears() throws {
        let gone = try board([.toDo: [cf(1)]], groom: #"{"CF-1":{}}"#)
        #expect(try task(gone, "CF-1").status == "Getting ready")
        let deciding = try board([.toDo: [cf(1)]], groom: #"{"CF-1":{"phase":"deciding","failedAt":\#(ms(ago(10)))}}"#)
        #expect(try task(deciding, "CF-1").status == "Getting ready")
        #expect(deciding.stuck().isEmpty)
    }

    @Test("AC4 the warning goes when the card leaves To Do", arguments: [ListKind.ready, .backlog, .needsYou])
    func leavesToDo(_ list: ListKind) throws {
        let s = try board([list: [cf(1)]], groom: #"{"CF-1":{"failedAt":\#(ms(ago(10)))}}"#)
        let t = try task(s, "CF-1")
        #expect(t.stuck == nil)
        #expect(t.groomFailureReason == nil)
        #expect(t.status == taskStatus(nil, in: list))
    }

    @Test("AC5 a card waiting for another still says so, and one with no failure is getting ready")
    func unchanged() throws {
        let s = try board([.toDo: [cf(3, dependsOn: 2), cf(4)], .building: [cf(2)]], groom: #"{"CF-9":{"failedAt":\#(ms(ago(10)))}}"#)
        #expect(try task(s, "CF-3").status == "Waiting for CF-2")
        #expect(try task(s, "CF-4").status == "Getting ready")
        #expect(s.stuck().isEmpty)
    }

    @Test("AC5 a failed card that waits for another keeps the wait on the Board and still counts as stuck")
    func waitAndFailureOnOneCard() throws {
        let s = try board([.toDo: [cf(3, dependsOn: 2)], .building: [cf(2)]], groom: #"{"CF-3":{"failedAt":\#(ms(ago(10)))}}"#)
        let t = try task(s, "CF-3")
        #expect(t.boardLine == "Waiting for CF-2")
        #expect(t.stuck == retry(ago(10)))
        #expect(s.stuck().map(\.id) == ["CF-3"])
    }

    @Test("AC1 the Board line of a failed card carries the retry time")
    func boardLine() throws {
        let s = try board([.toDo: [cf(1)]], groom: #"{"CF-1":{"failedAt":\#(ms(ago(40)))}}"#)
        #expect(try task(s, "CF-1").boardLine == retry(ago(40)))
    }

    @Test("AC2 a newer groom line without a reason clears the older one, and a reason keeps its own text")
    func latestLineWins() throws {
        let cleared = json([failedLine("CF-1", "older reason", at: ago(90)), failedLine("CF-1", "", at: ago(10))].joined(separator: "\n"))
        #expect(loadGroomReasons(cleared)["CF-1"] == nil)
        let kept = json(failedLine("CF-1", "  spawn failed\\n  exit 1 ") + "\n")
        #expect(loadGroomReasons(kept)["CF-1"] == "  spawn failed\n  exit 1 ")
    }

    @Test("AC1 AC3 a leftover card state does not hide a recent groom failure", arguments: [Phase.stopped, .building])
    func cardStateAndGroomFailure(_ phase: Phase) throws {
        var data = DispatcherData(cards: ["CF-1": CardState(shortLink: "CF-1", phase: phase)])
        data.groomFailures = try loadGroomFailures(state(#"{"CF-1":{"failedAt":\#(ms(ago(15)))}}"#))
        let s = buildSnapshot(boardLists: [CardList(name: "To Do", cards: [cf(1)])], dispatcher: data, t3: nil, now: noon)
        let t = try task(s, "CF-1")
        #expect(t.boardLine == retry(ago(15)))
        #expect(!t.running)
        #expect(s.stuck().map(\.id) == ["CF-1"])
    }

    @Test("AC1 AC3 a failed preparation outranks a leftover blocked builder")
    func outranksBlockedBuilder() throws {
        var data = DispatcherData(cards: ["CF-1": CardState(shortLink: "CF-1", phase: .building, blocked: 2)])
        data.groomFailures = try loadGroomFailures(state(#"{"CF-1":{"failedAt":\#(ms(ago(15)))}}"#))
        let s = buildSnapshot(boardLists: [CardList(name: "To Do", cards: [cf(1)])], dispatcher: data, t3: nil, now: noon)
        let t = try task(s, "CF-1")
        #expect(t.boardLine == retry(ago(15)))
        #expect(t.stuck == retry(ago(15)))
        #expect(s.stuck().map(\.id) == ["CF-1"])
    }

    @Test("AC5 with a leftover blocked builder, a failed card still names the card it waits for")
    func waitOutranksLeftoverBlock() throws {
        var data = DispatcherData(cards: ["CF-3": CardState(shortLink: "CF-3", phase: .building, blocked: 2)])
        data.groomFailures = try loadGroomFailures(state(#"{"CF-3":{"failedAt":\#(ms(ago(15)))}}"#))
        let s = buildSnapshot(boardLists: [CardList(name: "To Do", cards: [cf(3, dependsOn: 2)]), CardList(name: "Building", cards: [cf(2)])],
                              dispatcher: data, t3: nil, now: noon)
        let t = try task(s, "CF-3")
        #expect(t.boardLine == "Waiting for CF-2")
        #expect(t.stuck == retry(ago(15)))
        #expect(s.stuck().map(\.id) == ["CF-3"])
    }

    @Test("AC5 a failed card whose dependency was not found keeps that notice on the Board")
    func missingDependency() throws {
        let s = try board([.toDo: [cf(3, dependsOn: 7)]], groom: #"{"CF-3":{"failedAt":\#(ms(ago(15)))}}"#)
        let t = try task(s, "CF-3")
        #expect(t.boardLine == "Depends on a card that was not found")
        #expect(t.stuck == retry(ago(15)))
        #expect(s.stuck().map(\.id) == ["CF-3"])
    }

    @Test("Decider: a failed card behind CF-2 and a missing CF-7 keeps both dependency messages and still counts as stuck")
    func failureNextToBothDependencyMessages() throws {
        let failed = BoardCard(id: "CF-3", shortLink: "CF-3", name: "[Storefront] Task 3",
                                desc: "Repo: acme/shop\nDepends on: D1 CF-2, D2 CF-7", labels: [], lastActivity: noon)
        let s = try board([.toDo: [failed], .building: [cf(2)]], groom: #"{"CF-3":{"failedAt":\#(ms(ago(20)))}}"#)
        let t = try task(s, "CF-3")
        let missing = "Depends on a card that was not found"
        // Board: the wait on CF-2 and the warning about CF-7.
        #expect(t.boardLine == "Waiting for CF-2\n\(missing)")
        // Detail: the CF-7 warning is still there, next to the failure and its retry time.
        #expect(t.dependencyWarning == missing)
        #expect(t.groomFailure == retry(ago(20)))
        // Overview: counted among stuck tasks.
        #expect(s.stuck().map(\.id) == ["CF-3"])
    }

    @Test("AC5 a failed card keeps its dispatcher phase, so a card behind it that is done still frees the cards after it")
    func failureKeepsDependencyResolution() throws {
        var data = DispatcherData(cards: ["CF-2": CardState(shortLink: "CF-2", phase: .done)])
        let boardLists = [CardList(name: "To Do", cards: [cf(2), cf(3, dependsOn: 2)])]
        let before = buildSnapshot(boardLists: boardLists, dispatcher: data, t3: nil, now: noon)
        data.groomFailures = try loadGroomFailures(state(#"{"CF-2":{"failedAt":\#(ms(ago(10)))}}"#))
        let after = buildSnapshot(boardLists: boardLists, dispatcher: data, t3: nil, now: noon)
        #expect(try task(before, "CF-3").boardLine == "Getting ready")
        #expect(try task(after, "CF-3").boardLine == "Getting ready")
        #expect(try task(after, "CF-2").phase == .done)
        #expect(try task(after, "CF-2").boardLine == retry(ago(10)))
        #expect(after.stuck().map(\.id) == ["CF-2"])
    }

    @Test("AC5 one card with a recent failure, a pending dependency and a leftover phase still says what it waits for")
    func waitWithLeftoverPhase() throws {
        var data = DispatcherData(cards: ["CF-3": CardState(shortLink: "CF-3", phase: .stopped)])
        data.groomFailures = try loadGroomFailures(state(#"{"CF-3":{"failedAt":\#(ms(ago(10)))}}"#))
        let s = buildSnapshot(boardLists: [CardList(name: "To Do", cards: [cf(3, dependsOn: 2)]), CardList(name: "Building", cards: [cf(2)])],
                              dispatcher: data, t3: nil, now: noon)
        let t = try task(s, "CF-3")
        #expect(t.boardLine == "Waiting for CF-2")
        #expect(t.groomFailure == retry(ago(10)))
        #expect(s.stuck().map(\.id) == ["CF-3"])
    }

    @Test("F1 AC5 in pt-BR, one card with a recent failure and a pending dependency shows \"Aguardando CF-2\" on the Board and counts in the Overview")
    func waitInPortuguese() throws {
        let data = try Data(contentsOf: packageRoot.appendingPathComponent("Sources/CherryFlow/Resources/Shell.xcstrings"))
        let strings = try #require((try JSONSerialization.jsonObject(with: data) as? [String: Any])?["strings"] as? [String: [String: Any]])
        let values: [String: String] = strings.compactMapValues { entry in
            ((entry["localizations"] as? [String: Any])?["pt-BR"] as? [String: Any]).flatMap { ($0["stringUnit"] as? [String: Any])?["value"] as? String }
        }
        let pt: CoreTextHook = { key, table in table == "Shell" ? values[key] ?? key : key }
        let s = try withCoreText(pt) {
            try board([.toDo: [cf(3, dependsOn: 2)], .building: [cf(2)]], groom: #"{"CF-3":{"failedAt":\#(ms(ago(10)))}}"#)
        }
        let t = try task(s, "CF-3")
        #expect(t.boardLine == "Aguardando CF-2")
        #expect(!t.boardLine.contains("A preparação falhou"))
        #expect(t.groomFailure?.hasPrefix("A preparação falhou. Tenta de novo às ") == true)
        #expect(s.stuck().map(\.id) == ["CF-3"])
    }

    @Test("AC6 a missing or half-written event log still loads the Board")
    func tolerantLog() throws {
        let missing = try board([.toDo: [cf(1)]], groom: #"{"CF-1":{"failedAt":\#(ms(ago(5)))}}"#, log: nil)
        #expect(try task(missing, "CF-1").stuck == retry(ago(5)))
        #expect(try task(missing, "CF-1").groomFailureReason == nil)
        let cut = json(failedLine("CF-1", "first") + "\n" + #"{"t":"2026-12-08T11:58:00Z","card":"CF-1","error":"groom: sec"#)
        let s = try board([.toDo: [cf(1)]], groom: #"{"CF-1":{"failedAt":\#(ms(ago(5)))}}"#, log: cut)
        #expect(try task(s, "CF-1").groomFailureReason == "first")
    }

    @Test("Readiness and failures read the same groom map without getting in each other's way")
    func loaders() throws {
        let data = state(#"{"CF-1":{"failedAt":\#(ms(ago(5)))},"CF-2":{"phase":"escalated","askAt":\#(ms(ago(3))),"escalated":[{}]},"CF-3":{"phase":"deciding"}}"#)
        #expect(try loadGroomFailures(data) == ["CF-1": Date(timeIntervalSince1970: Double(ms(ago(5))) / 1000)])
        #expect(try loadReadiness(data).keys.sorted() == ["CF-2"])
        #expect(try loadGroomFailures(json(#"{"cards":{}}"#)).isEmpty)
    }
}
