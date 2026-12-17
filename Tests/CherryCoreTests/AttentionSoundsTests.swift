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

    // MARK: CF-400 ticks of the app

    @Test("S2 decisão toca uma vez com o app na frente ou não") func decisionOnceFrontOrNot() {
        for active in [true, false] {
            let options = notificationOptions(kind: .decision, appActive: active)
            #expect(Mirror(reflecting: options).children.map(\.label) == ["banner", "list"])
        }
        var book = AttentionSoundBook()
        let a = alert("decision-A", .decision)
        #expect(book.cues(alerts: [a], phases: nil, prefs: SoundPreferences()) == [.decision])
    }

    @Test("CF-400 simulated ticks: each moment plays its sound once") func ticks() {
        func at(_ seconds: Double) -> Date { noon.addingTimeInterval(seconds) }
        let prefs = SoundPreferences()
        var book = AttentionSoundBook()
        var watcher = Watcher()

        // Tick 1: the app's first look records what is there and plays nothing.
        let empty = DispatcherData(cards: ["id-X": CardState(shortLink: "X", phase: .building, phaseAt: ago(20))], readiness: [:])
        let first = watcher.look(Sighting(now: noon, awakeSince: ago(60), dispatcher: empty, stateSaved: noon))
        #expect(book.cues(alerts: first.show, phases: empty.cards.mapValues(\.phase), prefs: prefs).isEmpty)

        // Tick 2: a new card in `asking`, with its question on the board.
        let asking = DispatcherData(cards: ["id-X": CardState(shortLink: "X", phase: .asking, phaseAt: at(5), askAt: at(5))], readiness: [:])
        let lists = [TrelloList(name: "Needs Sergio", cards: [card("X", "[Storefront] Task X")])]
        let board = buildSnapshot(trello: lists, dispatcher: asking, t3: nil, comments: ["id-X": [TrelloComment(at: at(6), text: "Dispatcher | Sergio ask: Which colour?")]], now: at(10))
        let sighting = Sighting(now: at(10), awakeSince: ago(60), dispatcher: asking, stateSaved: at(10), board: board)
        let found = watcher.look(sighting)
        #expect(found.show.map(\.kind) == [.decision])
        #expect(book.cues(alerts: found.show, phases: asking.cards.mapValues(\.phase), prefs: prefs) == [.decision])

        // Tick 3: the same sighting again shows and plays nothing.
        let again = watcher.look(sighting)
        #expect(book.cues(alerts: again.show, phases: asking.cards.mapValues(\.phase), prefs: prefs).isEmpty)

        // A reminder of the same card plays nothing.
        let decision = found.show[0]
        let nudge = Alert(id: "nudge-\(decision.id)", kind: .decision, title: "Waiting 2 h: Task X", body: decision.body, card: decision.card)
        #expect(book.cues(alerts: [nudge], phases: nil, prefs: prefs).isEmpty)

        // A local stage ready to test plays approval.
        let stageSettings = ProjectSettings(stages: [.local, .prod], prodName: "production")
        var choices = defaultStageChoices(stageSettings)
        choices[1] = StageChoice(kind: .dev, on: false, reason: "not chosen")
        let draft = DeliverableDraft(feature: "iPad", name: "Invented app", promise: "All three", scenarios: [AcceptanceScenario(id: "S1", text: "It opens")], steps: "", stages: choices)
        var deliverables = DeliverableBook()
        _ = deliverables.save(Deliverable(draft: draft, project: "Invented", rollout: nil, estimate: nil, at: noon, stageCards: [.local: "CF-14", .prod: "CF-16"], settings: stageSettings), board: [], dispatcher: DispatcherData())
        let stageBoard = [FeatureCard(id: "CF-14", project: "Invented", feature: "iPad", seen: SeenCard(title: "CF-14", shortLink: "CF-14", stage: .needsYou, started: true))]
        _ = deliverables.look(stageBoard, dispatcher: DispatcherData(cards: ["CF-14": CardState(shortLink: "CF-14", phase: .asking, resumeTo: "stage")]))
        #expect(deliverables.deliverables[0].awaiting?.kind == .local)
        let ready = deliverableAlert(deliverables.deliverables[0], settings: stageSettings)
        #expect(book.cues(alerts: [ready], phases: nil, prefs: prefs) == [.approval])

        // The card reaches done in the phases.
        #expect(book.cues(alerts: [], phases: ["id-X": .done], prefs: prefs) == [.done])
        #expect(book.cues(alerts: [], phases: ["id-X": .done], prefs: prefs).isEmpty)

        // The dispatcher crashes for good.
        let faults = (1...3).map { DispatcherFault(at: ago(Double($0)), message: "fetch failed", fatal: true) }
        let crash = watcher.look(Sighting(now: noon, awakeSince: ago(60), stateSaved: noon, faults: faults))
        #expect(crash.show.map(\.kind) == [.dispatcher])
        #expect(book.cues(alerts: crash.show, phases: nil, prefs: prefs) == [.error])
    }

    @Test("CF-400 a card that moves to discarded plays nothing") func discarded() {
        var book = AttentionSoundBook()
        let prefs = SoundPreferences()
        _ = book.cues(alerts: [], phases: ["id-A": .building, "id-B": .waiting], prefs: prefs)
        // Discarded: the dispatcher stops it, or lets it go.
        #expect(book.cues(alerts: [], phases: ["id-A": .stopped], prefs: prefs).isEmpty)
        #expect(book.cues(alerts: [], phases: [:], prefs: prefs).isEmpty)
    }
}
