import Foundation
import Testing
@testable import CherryCore

@Suite struct NativeActivityTests {
    private func session(_ id: String = "cf-a", state: String = "running", minutes: Double) -> NativeSessionActivity {
        NativeSessionActivity(id: id, state: state, lastEventAt: ago(minutes).ISO8601Format())
    }

    @Test("S3 native event time drives the board's silence warning")
    func silence() {
        let state = CardState(shortLink: "AAAA1111", phase: .building, phaseAt: ago(90), builder: "cf-a")
        for (minutes, reason) in [(31.0, "No activity for 31 min"), (5.0, nil)] {
            let activity = mergedActivity(t3: nil, native: nativeActivity([session(minutes: minutes)]))
            #expect(stuckReason(card("AAAA1111"), state, list: .building, t3: activity, known: [], now: noon) == reason)
        }
    }

    @Test("S5 mixed activity keeps legacy threads and prefers the native record for a shared id")
    func merge() {
        let legacy = T3Thread(id: "old-thread", updatedAt: ago(9), active: true)
        let overlap = T3Thread(id: "cf-a", updatedAt: ago(8), active: false)
        let native = nativeActivity([session(state: "waiting", minutes: 1)])
        let merged = mergedActivity(t3: T3Activity([legacy, overlap]), native: native)
        #expect(merged.threads == [
            legacy.id: legacy,
            overlap.id: T3Thread(id: "cf-a", updatedAt: ago(1), active: true)
        ])
    }

    @Test("S5 T3 is needed only for current legacy threads on nonterminal cards")
    func needsLegacy() {
        let native = CardState(shortLink: "AAAA1111", phase: .verifying, builder: "old-builder", verifier: "cf-a")
        let legacy = CardState(shortLink: "BBBB2222", phase: .building, builder: "old-thread")
        let done = CardState(shortLink: "CCCC3333", phase: .done, builder: "old-done")
        #expect(!t3Needed(dispatcher: DispatcherData(cards: ["id-a": native, "id-c": done])))
        let mixed = DispatcherData(cards: ["id-a": native, "id-b": legacy, "id-c": done])
        #expect(t3Needed(dispatcher: mixed))
        for list in [ListKind.done, .discarded, .backlog] {
            #expect(!t3Needed(dispatcher: mixed, lists: [TrelloList(name: list.rawValue, cards: [card("a"), card("b"), card("c")])]))
        }
    }

    @Test("The native last event gives the same failed verdict as a T3 message")
    func failedVerdict() throws {
        let message = "**VERDICT:** FAIL\n1. Water the seedlings."
        let last = try JSONSerialization.data(withJSONObject: [
            "seq": 5, "type": "turnEnded", "text": message, "json": #"{"isError":false}"#
        ])
        let legacy = try JSONSerialization.data(withJSONObject: [
            "projection": ["turnItems": [["role": "assistant", "kind": "message", "text": message]]]
        ])
        #expect(nativeVerdict(lastJSON: last) == "1. Water the seedlings.")
        #expect(nativeVerdict(lastJSON: last) == decodeFailedVerdict(legacy))
        let user = try JSONEncoder().encode(["type": "user", "text": message])
        #expect(nativeVerdict(lastJSON: user) == nil)
    }

    @Test("Send-back follows the native builder's state and last event")
    func follow() throws {
        let state = CardState(shortLink: "AAAA1111", phase: .approval, builder: "cf-a", head: "abc123")
        let pr = PRMergeState(mergeable: "MERGEABLE", mergeStateStatus: "CLEAN", headRefOid: "abc123")
        let plan = try sendBackPlan(state: state, ask: nil, current: pr, note: "Water the seedlings.").get()
        let sent = SentBack(plan: plan, progress: SendBackProgress(told: true, commented: true, moved: true), at: ago(30))
        for (status, active, expected) in [("running", true, SentBackStep.wait), ("idle", false, .noPush)] {
            let thread = nativeActivity([session(state: status, minutes: 11)]).threads["cf-a"]
            let legacy = T3Thread(id: "cf-a", updatedAt: ago(11), active: active)
            #expect(followSentBack(sent, state: state, thread: thread, now: noon) == expected)
            #expect(followSentBack(sent, state: state, thread: thread, now: noon) == followSentBack(sent, state: state, thread: legacy, now: noon))
        }
    }
}
