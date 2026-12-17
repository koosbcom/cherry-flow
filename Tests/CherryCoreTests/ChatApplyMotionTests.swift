import Testing
@testable import CherryCore

/// CF-390: the proposal footer moves between Apply, Applying… and Applied with a transition, and Applied pulses once.
@Suite struct ChatApplyMotionTests {
    @Test("CF-390 AC1 the footer phase follows the state and the applying flag") func phases() {
        #expect(chatApplyPhase(state: .ready, applying: false) == .button)
        #expect(chatApplyPhase(state: .ready, applying: true) == .applying)
        #expect(chatApplyPhase(state: .applying, applying: false) == .applying)
        #expect(chatApplyPhase(state: .applied, applying: false) == .applied)
        // A proposal still in the applying set shows Applying… until the set lets it go.
        #expect(chatApplyPhase(state: .applied, applying: true) == .applying)
    }

    @Test("CF-390 AC4 failed, refused and changed proposals keep the Apply button") func others() {
        #expect(chatApplyPhase(state: .failed("Not applied"), applying: false) == .button)
        #expect(chatApplyPhase(state: .refused("No"), applying: false) == .button)
        #expect(chatApplyPhase(state: .stale("Changed since", fresh: nil), applying: false) == .button)
    }

    @Test("CF-390 AC2 the check pulses only when Applied arrives during this view") func pulse() {
        #expect(chatApplyPulses(from: .applying, to: .applied, reduceMotion: false))
        #expect(chatApplyPulses(from: .button, to: .applied, reduceMotion: false))
        #expect(!chatApplyPulses(from: .applied, to: .applied, reduceMotion: false))
        #expect(!chatApplyPulses(from: .button, to: .applying, reduceMotion: false))
        #expect(!chatApplyPulses(from: .applied, to: .button, reduceMotion: false))
    }

    @Test("CF-390 AC3 Reduce Motion means no scale and no pulse, only the change") func still() {
        #expect(chatApplyMotion(reduceMotion: false) == .fadeAndScale)
        #expect(chatApplyMotion(reduceMotion: true) == .fade)
        #expect(!chatApplyPulses(from: .applying, to: .applied, reduceMotion: true))
    }
}
