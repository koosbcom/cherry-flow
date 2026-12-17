import Foundation
import Testing
@testable import CherryCore

/// CF-356: one sound per send and one per answer, driven by the real `ChatSession` steps the app takes.
@Suite struct ChatSoundsTests {
    private let context = ChatScreenContext(screen: "Board", project: "Storefront", card: "CF-12")

    /// Plays every change as the app does: marks before, change, marks after.
    private func cues(_ chat: inout ChatSession, muted: Bool = false, _ change: (inout ChatSession) -> Void) -> [ChatSoundCue] {
        let before = chat.turnMarks
        change(&chat)
        return chatSoundCues(from: before, to: chat.turnMarks, muted: muted)
    }

    @Test("CF-356 sending plays the send sound once") func sendOnce() {
        var chat = ChatSession()
        #expect(cues(&chat) { _ = $0.begin("Why is it stuck?", context: context) } == [.sent])
        // Later changes while the answer is on its way play nothing more.
        #expect(cues(&chat) { $0.working = true }.isEmpty)
        #expect(cues(&chat) { $0.problem = "slow" }.isEmpty)
    }

    @Test("CF-356 the answer plays the receive sound once") func receiveOnce() {
        var chat = ChatSession()
        _ = chat.begin("Why is it stuck?", context: context)
        #expect(cues(&chat) { $0.finish(ChatTurn(question: "Why is it stuck?", context: context, answer: "It waits on a review.")) } == [.received])
        // The app then clears `working` and may settle proposals: no second sound.
        #expect(cues(&chat) { $0.working = false }.isEmpty)
        #expect(cues(&chat) { $0.turns[0].answer = "It waits on a review." }.isEmpty)
    }

    @Test("CF-356 a whole session copied back after the answer plays one receive sound") func copiedSession() {
        // `askChat` runs `ask` on a copy and assigns it back in one step.
        var chat = ChatSession()
        _ = chat.begin("Rewrite the text", context: context)
        var copy = chat
        copy.finish(ChatTurn(question: "Rewrite the text", context: context, answer: "Done."))
        copy.working = false
        #expect(cues(&chat) { $0 = copy } == [.received])
        #expect(cues(&chat) { $0 = copy }.isEmpty)
    }

    @Test("CF-356 two questions give two sends and two answers") func twoTurns() {
        var chat = ChatSession()
        var heard: [ChatSoundCue] = []
        for question in ["First?", "Second?"] {
            heard += cues(&chat) { _ = $0.begin(question, context: context) }
            heard += cues(&chat) { $0.finish(ChatTurn(question: question, context: context, answer: "Yes.")) }
        }
        #expect(heard == [.sent, .received, .sent, .received])
    }

    @Test("CF-356 a failed turn and New chat play no receive sound") func noSoundOnDrop() {
        var chat = ChatSession()
        _ = chat.begin("Will this fail?", context: context)
        #expect(cues(&chat) { _ = $0.dropPending() }.isEmpty)
        _ = chat.begin("Again?", context: context)
        #expect(cues(&chat) { $0.newChat() }.isEmpty)
    }

    @Test("CF-356 asking again over a pending turn plays one send") func replacePending() {
        var chat = ChatSession()
        _ = chat.begin("First?", context: context)
        #expect(cues(&chat) { _ = $0.begin("First, reworded?", context: context) } == [.sent])
    }

    @Test("CF-356 muted plays nothing") func muted() {
        var chat = ChatSession()
        #expect(cues(&chat, muted: true) { _ = $0.begin("Quiet?", context: context) }.isEmpty)
        #expect(cues(&chat, muted: true) { $0.finish(ChatTurn(question: "Quiet?", context: context, answer: "Yes.")) }.isEmpty)
    }

    @Test("CF-356 Reduce Motion turns entries into a fade") func reduceMotion() {
        #expect(chatEntryMotion(reduceMotion: true) == .fade)
        #expect(chatEntryMotion(reduceMotion: false) == .slide)
    }

    /// CF-398: the attention sounds, named here as text so this test does not wait on their cue type.
    private static let attentionSounds = ["attention-decision.wav", "attention-approval.wav", "attention-done.wav", "attention-error.wav"]

    @Test("CF-356 every chat sound ships and has its license recorded") func licenses() throws {
        let folder = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/CherryFlow/Resources/Sounds", isDirectory: true)
        let license = try String(contentsOf: folder.appendingPathComponent("LICENSE.md"), encoding: .utf8)
        let files = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasSuffix(".wav") }
        #expect(Set(files) == Set(ChatSoundCue.allCases.map { "\($0.resource).wav" } + Self.attentionSounds))
        for file in files {
            let row = license.split(separator: "\n").first { $0.hasPrefix("| \(file) |") }
            #expect(row?.contains("CC0") == true, "no license row for \(file)")
        }
    }
}
