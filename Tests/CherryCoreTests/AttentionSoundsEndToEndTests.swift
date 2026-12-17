import Foundation
import Testing
@testable import CherryCore

/// CF-402: end to end, from a dispatcher event, a deliverable or the chat to the sound that would play (or not), with the
/// switches saved in a real `UserDefaults`. Tests stop at the cue's `resource` and the bundled file; nothing plays audio.
@Suite struct AttentionSoundsEndToEndTests {
    /// Stands in for `SoundPlayer`: writes down the `resource` of each cue it is asked to play.
    private final class FakePlayer {
        var played: [String] = []
        func play(_ cues: [AttentionSoundCue]) { played += cues.map(\.resource) }
        func play(_ cues: [ChatSoundCue]) { played += cues.map(\.resource) }
    }

    /// A `UserDefaults` of its own, removed when `body` ends.
    private func withDefaults(_ body: (String, UserDefaults) throws -> Void) throws {
        let suite = "AttentionSoundsEndToEndTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        try body(suite, defaults)
    }

    private func at(_ seconds: Double) -> Date { noon.addingTimeInterval(seconds) }

    private let context = ChatScreenContext(screen: "Board", project: "Storefront", card: "CF-12")

    /// The app's tick: what the watcher shows goes to the book, and the book's cues to the player.
    private struct App {
        var watcher = Watcher()
        var book = AttentionSoundBook()
        var store: SoundPreferencesStore
        let player = FakePlayer()

        @discardableResult
        mutating func tick(_ sighting: Sighting, phases: [String: Phase]? = nil, extra: [Alert] = []) -> [Alert] {
            let shown = watcher.look(sighting).show + extra
            player.play(book.cues(alerts: shown, phases: phases ?? sighting.dispatcher?.cards.mapValues(\.phase), prefs: store.prefs))
            return shown
        }

        /// The first look only records, the way the app starts.
        mutating func start() {
            let quiet = DispatcherData(cards: ["id-X": CardState(shortLink: "X", phase: .building, phaseAt: ago(20))], readiness: [:])
            tick(Sighting(now: noon, awakeSince: ago(60), dispatcher: quiet, stateSaved: noon))
        }
    }

    /// A new card `X` in `asking`, with its question on the board.
    private func askingSighting() -> (Sighting, DispatcherData) {
        let asking = DispatcherData(cards: ["id-X": CardState(shortLink: "X", phase: .asking, phaseAt: at(5), askAt: at(5))], readiness: [:])
        let lists = [TrelloList(name: "Needs Sergio", cards: [card("X", "[Storefront] Task X")])]
        let board = buildSnapshot(trello: lists, dispatcher: asking, t3: nil, comments: ["id-X": [TrelloComment(at: at(6), text: "Dispatcher | Sergio ask: Which colour?")]], now: at(10))
        return (Sighting(now: at(10), awakeSince: ago(60), dispatcher: asking, stateSaved: at(10), board: board), asking)
    }

    /// The dispatcher crashing for good.
    private func crashSighting() -> Sighting {
        let faults = (1...3).map { DispatcherFault(at: ago(Double($0)), message: "fetch failed", fatal: true) }
        return Sighting(now: noon, awakeSince: ago(60), stateSaved: noon, faults: faults)
    }

    /// The wav's format code, or nil when it is not a RIFF/WAVE file with a `fmt ` chunk.
    private func wavFormat(_ data: Data) -> UInt16? {
        let bytes = [UInt8](data)
        func u16(_ i: Int) -> UInt16 { UInt16(bytes[i]) | UInt16(bytes[i + 1]) << 8 }
        func u32(_ i: Int) -> Int { Int(u16(i)) | Int(u16(i + 2)) << 16 }
        guard bytes.count >= 12, bytes[0..<4].elementsEqual("RIFF".utf8), bytes[8..<12].elementsEqual("WAVE".utf8) else { return nil }
        var i = 12
        while i + 8 <= bytes.count {
            let size = u32(i + 4)
            if bytes[i..<i + 4].elementsEqual("fmt ".utf8), size >= 16, i + 8 + 2 <= bytes.count { return u16(i + 8) }
            i += 8 + size + size % 2
        }
        return nil
    }

    @Test("S1 every cue's resource ships as a distinct PCM wav") func files() throws {
        let folder = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/CherryFlow/Resources/Sounds", isDirectory: true)
        let resources = AttentionSoundCue.allCases.map(\.resource) + ChatSoundCue.allCases.map(\.resource)
        #expect(resources.count == 6)
        var seen: [Data] = []
        for name in resources {
            let data = try Data(contentsOf: folder.appendingPathComponent("\(name).wav"))
            #expect(wavFormat(data) == 1, "\(name).wav does not open as PCM")
            #expect(!seen.contains(data), "\(name).wav repeats another sound")
            seen.append(data)
        }
        #expect(Set(seen).count == 6)
    }

    @Test("S2 a new decision plays once, its notification never asks for a sound") func decisionOnce() throws {
        try withDefaults { _, defaults in
            var app = App(store: SoundPreferencesStore(defaults: defaults))
            app.start()
            #expect(app.player.played.isEmpty)

            let (sighting, _) = askingSighting()
            let shown = app.tick(sighting)
            #expect(shown.map(\.kind) == [.decision])
            #expect(app.player.played == ["attention-decision"])

            // The notification has no sound field and keeps to the list or banner, app in front or not.
            for active in [true, false] {
                let options = notificationOptions(kind: .decision, appActive: active)
                #expect(Mirror(reflecting: options).children.map(\.label) == ["banner", "list"])
                #expect(options.list)
                #expect(options.banner == !active)
            }

            // The same sighting again and a reminder of it play nothing.
            app.tick(sighting)
            let nudge = Alert(id: "nudge-\(shown[0].id)", kind: .decision, title: "Waiting 2 h: Task X", body: shown[0].body, card: shown[0].card)
            app.player.play(app.book.cues(alerts: [nudge], phases: nil, prefs: app.store.prefs))
            #expect(app.player.played == ["attention-decision"])
        }
    }

    @Test("S3 done switched off stays off after reopening, decision and error still play") func doneOff() throws {
        try withDefaults { suite, defaults in
            var app = App(store: SoundPreferencesStore(defaults: defaults))
            app.store.prefs[.done] = false
            app.start()

            // The card reaches done: nothing.
            let done = DispatcherData(cards: ["id-X": CardState(shortLink: "X", phase: .done, phaseAt: at(1))], readiness: [:])
            app.tick(Sighting(now: at(2), awakeSince: ago(60), dispatcher: done, stateSaved: at(2)))
            #expect(app.player.played.isEmpty)

            // A decision and an error still play.
            let (sighting, _) = askingSighting()
            app.tick(sighting)
            app.tick(crashSighting(), phases: nil)
            #expect(app.player.played == ["attention-decision", "attention-error"])

            // Reopen: a new UserDefaults on the same suite reads done as off.
            let reopened = try #require(UserDefaults(suiteName: suite))
            let prefs = SoundPreferences.load(from: reopened)
            #expect(!prefs[.done] && !prefs.plays(.done))
            #expect(prefs[.decision] && prefs[.error] && !prefs.allMuted)
        }
    }

    @Test("S4 mute everything silences decision, error and the chat, alerts still show") func allMuted() throws {
        try withDefaults { _, defaults in
            var app = App(store: SoundPreferencesStore(defaults: defaults))
            app.store.prefs.allMuted = true
            app.start()

            let (sighting, _) = askingSighting()
            let decision = app.tick(sighting)
            let error = app.tick(crashSighting(), phases: nil)
            #expect(decision.map(\.kind) == [.decision])
            #expect(error.map(\.kind) == [.dispatcher])
            #expect(notificationOptions(kind: .decision, appActive: false).banner)
            #expect(notificationOptions(kind: .dispatcher, appActive: true).banner)

            // The chat's answer arrives.
            var chat = ChatSession()
            chat.begin("Why is it stuck?", context: context)
            let before = chat.turnMarks
            chat.finish(ChatTurn(question: "Why is it stuck?", context: context, answer: "It waits on a review."))
            app.player.play(chatSoundCues(from: before, to: chat.turnMarks, prefs: app.store.prefs))
            #expect(app.player.played.isEmpty)

            // Unmuted, the same answer would have played.
            #expect(chatSoundCues(from: before, to: chat.turnMarks, prefs: SoundPreferences()) == [.received])
        }
    }

    @Test("S5 the chat button and the Settings switch are one saved value") func chatInSync() throws {
        try withDefaults { suite, defaults in
            let store = SoundPreferencesStore(defaults: defaults)
            store.chatMuted = true // what the chat's button does
            #expect(store.prefs.chatOn == false) // what the Settings switch shows
            #expect(SoundPreferencesStore(defaults: try #require(UserDefaults(suiteName: suite))).chatMuted)

            store.prefs.chatOn = true // the Settings switch turned back on
            #expect(store.chatMuted == false)
            let reopened = SoundPreferencesStore(defaults: try #require(UserDefaults(suiteName: suite)))
            #expect(reopened.chatMuted == false && reopened.prefs.chatOn)
        }
    }
}
