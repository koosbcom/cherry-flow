import Foundation
import Testing
@testable import CherryCore

@Suite struct SpeedTests {
    @Test("T33 snapshot under one second") func snapshot() {
        let cards = (0..<300).map { card(String(format: "C%07d", $0), "[Storefront] Task \($0)", desc: "Topic: Checkout\nDepends on: D1 C0000001 merged") }
        let names = ["To Do", "Ready", "Building", "Verifying", "Needs Sergio", "Backlog"]
        let lists = names.enumerated().map { i, n in CardList(name: n, cards: cards.enumerated().filter { $0.offset % 6 == i }.map(\.element)) }
        let states = Dictionary(uniqueKeysWithValues: cards.map { ($0.id, CardState(shortLink: $0.shortLink, phase: .building, builder: $0.id)) })
        let log = Data((0..<50_000).map { #"{"t":"2026-12-08T\#(String(format: "%02d:%02d", $0 / 60 % 12, $0 % 60)):00.000Z","card":"C\#(String(format: "%07d", $0 % 300))","from":"ci","to":"\#($0 % 2 == 0 ? "building" : "done")"}"# }.joined(separator: "\n").utf8)
        let clock = ContinuousClock(); var shown = 0, counted = 0
        let took = clock.measure {
            let events = loadEvents(log); counted = events.count
            shown = buildSnapshot(boardLists: lists, dispatcher: DispatcherData(cards: states, events: events), t3: nil, now: noon).tasks.count
            _ = cycleTime(events, only: nil, now: noon)
        }
        #expect(shown == 300 && counted == 50_000)
        #if DEBUG
        #expect(took < .seconds(15)) // the one-second limit is for release builds
        #else
        #expect(took < .seconds(1))
        #endif
    }
}
