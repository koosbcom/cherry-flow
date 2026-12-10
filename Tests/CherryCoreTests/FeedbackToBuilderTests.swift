import Foundation
import Testing
@testable import CherryCore

// Sergio, 2026-12-10: "when I send this kind of feedback, it needs to get to the builder." With resume.to `ci` the dispatcher passes
// an answer's text to nobody, but it reads `override:` in building, ci and verifying. So the app sends the answer, and once the
// dispatcher has picked it up, the same text as an override. Every sample is invented.

private let noon = Date(timeIntervalSince1970: 1_796_731_200)

@Suite struct FeedbackToBuilderTests {
    let ci = AnswerWindow(askAt: noon, phaseAt: noon, resumeTo: "ci")

    @Test("R90 a typed answer on a checks question goes on to the builder as an override") func typed() {
        #expect(overrideAfter("  Branch is out of date with main\n", typed: true, window: ci) == "override: Branch is out of date with main")
    }

    @Test("R90 a button, a bare retry, or a question whose answer reaches the builder anyway, has no override") func notFeedback() {
        #expect(overrideAfter("Check again", typed: false, window: ci) == nil)
        for word in ["retry", "Re-run", "check again", "go", "  "] { #expect(overrideAfter(word, typed: true, window: ci) == nil, "\(word)") }
        for to in ["building", "verifying", "waiting", "starting", nil] {
            #expect(overrideAfter("Use the new API", typed: true, window: AnswerWindow(askAt: noon, resumeTo: to)) == nil, "\(to ?? "nil")")
        }
        #expect(overrideAfter("x", typed: true, window: AnswerWindow(askAt: noon, resumeTo: "ci", questions: 2)) == nil)
    }

    @Test("R90 the dispatcher reads an override only while the card is building, in ci or verifying") func phases() {
        func data(_ p: Phase) -> DispatcherData { DispatcherData(cards: ["CF-1": CardState(shortLink: "CF-1", phase: p)]) }
        for p in [Phase.building, .ci, .verifying] { #expect(overrideProblem(card: "CF-1", dispatcher: data(p)) == nil) }
        for p in [Phase.asking, .waiting, .approval, .done, .stopped] { #expect(overrideProblem(card: "CF-1", dispatcher: data(p)) != nil) }
        #expect(overrideProblem(card: "CF-9", dispatcher: data(.ci)) != nil)
    }

    @Test("R90 the screen says the text will reach the builder") func reach() {
        #expect(answerReach(ci)?.contains("builder") == true)
        #expect(answerReach(ci)?.contains("will not get") == false)
    }

    @Test("R90 an override still to send survives a restart; older files still open") func saved() throws {
        var f = FollowedAnswer(card: "CF-1", window: ci, title: "T", at: noon)
        f.followUp = "override: rebase on main"
        let back = try JSONDecoder().decode(FollowedAnswer.self, from: JSONEncoder().encode(f))
        #expect(back.followUp == "override: rebase on main")
        let old = try JSONEncoder().encode(FollowedAnswer(card: "CF-1", window: ci, title: "T", at: noon))
        let stripped = try JSONSerialization.data(withJSONObject: (try JSONSerialization.jsonObject(with: old) as! [String: Any]).filter { $0.key != "followUp" })
        #expect(try JSONDecoder().decode(FollowedAnswer.self, from: stripped).followUp == nil)
    }
}
