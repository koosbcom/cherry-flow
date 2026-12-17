import Foundation
import Testing
@testable import CherryCore

/// CF-397: which event plays which attention sound, what silences it, and how one event never plays twice.
@Suite struct AttentionSoundsTests {
    private func alert(_ id: String, _ kind: Alert.Kind, _ title: String = "Task A needs you") -> Alert {
        Alert(id: id, kind: kind, title: title, body: "Invented body", card: "id-A")
    }

    private func off(_ cue: AttentionSoundCue) -> SoundPreferences {
        var prefs = SoundPreferences()
        prefs[cue] = false
        return prefs
    }

    // MARK: The map

    @Test("S1 each alert kind has its sound") func kinds() {
        #expect(attentionCue(for: alert("decision-A", .decision)) == .decision)
        #expect(attentionCue(for: alert("plan-A", .plan)) == .decision)
        #expect(attentionCue(for: alert("deliverable-A", .deliverable)) == .approval)
        #expect(attentionCue(for: alert("stuck-A", .stuck)) == .error)
        #expect(attentionCue(for: alert("dispatcher", .dispatcher)) == .error)
        #expect(attentionCue(for: alert("disk", .disk)) == .error)
    }

    @Test("S1 a reminder or the test notification plays nothing") func remindersAndTest() {
        #expect(attentionCue(for: alert("nudge-decision-A", .decision)) == nil)
        #expect(attentionCue(for: alert("nudge-x", .stuck)) == nil)
        #expect(attentionCue(for: alert("test", .dispatcher)) == nil)
        var book = AttentionSoundBook()
        #expect(book.cues(alerts: [alert("nudge-A", .decision), alert("test", .dispatcher)], phases: nil, prefs: SoundPreferences()).isEmpty)
    }

    @Test("S1 every cue names its file") func resources() {
        #expect(AttentionSoundCue.allCases.map(\.resource) == ["attention-decision", "attention-approval", "attention-done", "attention-error"])
    }

    // MARK: Once per event

    @Test("S2 o mesmo evento chega duas vezes e toca uma vez") func sameEventTwice() {
        var book = AttentionSoundBook()
        let prefs = SoundPreferences()
        let a = alert("decision-A", .decision)
        #expect(book.cues(alerts: [a], phases: nil, prefs: prefs) == [.decision])
        #expect(book.cues(alerts: [a], phases: nil, prefs: prefs).isEmpty)
        var other = AttentionSoundBook()
        #expect(other.cues(alerts: [a, a], phases: nil, prefs: prefs) == [.decision])
    }

    @Test("S2 the same id with a new title is a new stage and plays again") func newStage() {
        var book = AttentionSoundBook()
        let prefs = SoundPreferences()
        #expect(book.cues(alerts: [alert("deliverable-A", .deliverable, "Stage 1 is ready")], phases: nil, prefs: prefs) == [.approval])
        #expect(book.cues(alerts: [alert("deliverable-A", .deliverable, "Stage 2 is ready")], phases: nil, prefs: prefs) == [.approval])
    }

    @Test("S2 each event gives its own cue, none are merged") func noMerging() {
        var book = AttentionSoundBook()
        let cues = book.cues(alerts: [alert("decision-A", .decision), alert("decision-B", .decision), alert("disk", .disk)], phases: nil, prefs: SoundPreferences())
        #expect(cues == [.decision, .decision, .error])
    }

    @Test("S2 the book keeps at most 500 events, dropping the oldest") func bounded() {
        var book = AttentionSoundBook()
        let prefs = SoundPreferences()
        let many = (0..<501).map { alert("decision-\($0)", .decision) }
        #expect(book.cues(alerts: many, phases: nil, prefs: prefs).count == 501)
        #expect(book.cues(alerts: [many[500]], phases: nil, prefs: prefs).isEmpty)
        #expect(book.cues(alerts: [many[0]], phases: nil, prefs: prefs) == [.decision])
    }

    @Test("S2 the same event at both ends of a batch longer than the limit plays once") func repeatedAcrossLongBatch() {
        var book = AttentionSoundBook()
        let prefs = SoundPreferences()
        let a = alert("decision-A", .decision)
        let between = (0..<500).map { alert("decision-\($0)", .decision) }
        #expect(book.cues(alerts: [a] + between + [a], phases: nil, prefs: prefs).count == 501)
        // Between calls the book keeps the newest 500: the first one is gone, the last one is still known.
        #expect(book.cues(alerts: [between[499]], phases: nil, prefs: prefs).isEmpty)
        #expect(book.cues(alerts: [a], phases: nil, prefs: prefs) == [.decision])
    }

    // MARK: Done

    @Test("S3 the first reading of phases only records") func firstReading() {
        var book = AttentionSoundBook()
        #expect(book.cues(alerts: [], phases: ["id-A": .done, "id-B": .building], prefs: SoundPreferences()).isEmpty)
        #expect(book.cues(alerts: [], phases: ["id-A": .done, "id-B": .building], prefs: SoundPreferences()).isEmpty)
    }

    @Test("S3 a card that reaches done plays done once") func doneOnce() {
        var book = AttentionSoundBook()
        let prefs = SoundPreferences()
        _ = book.cues(alerts: [], phases: ["id-A": .building, "id-B": .ci], prefs: prefs)
        #expect(book.cues(alerts: [], phases: ["id-A": .done, "id-B": .done], prefs: prefs) == [.done, .done])
        #expect(book.cues(alerts: [], phases: ["id-A": .done, "id-B": .done], prefs: prefs).isEmpty)
        #expect(book.cues(alerts: [], phases: nil, prefs: prefs).isEmpty)
    }

    @Test("S3 card concluído com o interruptor desligado não toca") func doneSwitchedOff() {
        var book = AttentionSoundBook()
        _ = book.cues(alerts: [], phases: ["id-A": .building], prefs: SoundPreferences())
        #expect(book.cues(alerts: [], phases: ["id-A": .done], prefs: off(.done)).isEmpty)
        // Heard while off: switching it back on does not play it late.
        #expect(book.cues(alerts: [], phases: ["id-A": .done], prefs: SoundPreferences()).isEmpty)
    }

    // MARK: Switches and mute

    @Test("S4 a cue switched off or everything muted plays nothing, and the event counts as heard") func silenced() {
        var book = AttentionSoundBook()
        let decision = alert("decision-A", .decision), error = alert("disk", .disk)
        #expect(book.cues(alerts: [decision], phases: nil, prefs: off(.decision)).isEmpty)
        #expect(book.cues(alerts: [decision], phases: nil, prefs: SoundPreferences()).isEmpty)
        #expect(book.cues(alerts: [error], phases: nil, prefs: off(.error)).isEmpty)
        var muted = SoundPreferences()
        muted.allMuted = true
        var fresh = AttentionSoundBook()
        #expect(fresh.cues(alerts: [alert("decision-B", .decision), alert("dispatcher", .dispatcher)], phases: nil, prefs: muted).isEmpty)
        #expect(fresh.cues(alerts: [alert("decision-B", .decision), alert("dispatcher", .dispatcher)], phases: nil, prefs: SoundPreferences()).isEmpty)
        // Another cue stays on.
        #expect(book.cues(alerts: [alert("deliverable-A", .deliverable)], phases: nil, prefs: off(.decision)) == [.approval])
    }

    @Test("S4 the chat goes quiet when switched off or when everything is muted") func chat() {
        let old = [ChatTurnMark(id: "t1", pending: false)]
        let new = old + [ChatTurnMark(id: "t2", pending: true)]
        #expect(chatSoundCues(from: old, to: new, prefs: SoundPreferences()) == [.sent])
        var chatOff = SoundPreferences()
        chatOff.chatOn = false
        #expect(chatSoundCues(from: old, to: new, prefs: chatOff).isEmpty)
        var muted = SoundPreferences()
        muted.allMuted = true
        #expect(chatSoundCues(from: old, to: new, prefs: muted).isEmpty)
    }

    // MARK: Preferences

    @Test("S5 everything is on by default") func defaults() {
        let prefs = SoundPreferences()
        #expect(!prefs.allMuted && prefs.chatOn)
        #expect(AttentionSoundCue.allCases.allSatisfy { prefs[$0] })
    }

    @Test("S5 preferences saved and loaded come back the same") func roundTrip() throws {
        let suite = "AttentionSoundsTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(SoundPreferences.load(from: defaults) == SoundPreferences())
        var prefs = SoundPreferences()
        prefs.allMuted = true
        prefs.chatOn = false
        prefs[.approval] = false
        prefs[.error] = false
        prefs.save(to: defaults)
        #expect(SoundPreferences.load(from: defaults) == prefs)
        #expect(defaults.bool(forKey: "soundsAllMuted") && defaults.bool(forKey: "chatSoundsMuted"))
        #expect(defaults.object(forKey: "attentionSound.approval") as? Bool == false)
        #expect(defaults.object(forKey: "attentionSound.decision") as? Bool == true)
    }

    @Test("S5 a chat muted before keeps reading as off") func chatMutedBefore() throws {
        let suite = "AttentionSoundsTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: chatSoundsMutedKey)
        let prefs = SoundPreferences.load(from: defaults)
        #expect(!prefs.chatOn && !prefs.allMuted && prefs[.decision])
    }
}
