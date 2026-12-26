import Testing
@testable import CherryCore

/// CF-595: the chat and the card panel come in from the trailing edge the same way.
@Suite struct SidePanelMotionTests {
    @Test("CF-595 AC1 a side panel slides in from the trailing edge while it fades") func slides() {
        #expect(sidePanelMotion(reduceMotion: false) == .slideFromTrailing)
    }

    @Test("CF-595 AC3 with Reduce Motion a side panel only fades") func fadesWhenStill() {
        #expect(sidePanelMotion(reduceMotion: true) == .fade)
    }
}
