import Foundation
import Testing
@testable import CherryCore

/// Every card, thread and repo here is invented.
private func at(_ seconds: Double) -> String {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return f.string(from: noon.addingTimeInterval(seconds))
}
private func phase(_ s: Double, _ card: String, _ from: String, _ to: String) -> String { #"{"t":"\#(at(s))","card":"\#(card)","from":"\#(from)","to":"\#(to)"}"# }
private func act(_ s: Double, _ text: String, dry: Bool = false) -> String { #"{"t":"\#(at(s))","act":"\#(text)","dry":\#(dry)}"# }
private func log(_ lines: [String]) -> Data { Data(lines.joined(separator: "\n").utf8) }

/// One tick per transition, a minute apart, on invented cards.
private func everyTransition(except skipped: Set<ShadowTransition> = [], thread: String = "aaaa", dry: Bool = false) -> [String] {
    var lines: [String] = []
    func add(_ t: ShadowTransition, _ make: (Double) -> [String]) {
        if skipped.contains(t) { return }
        lines += make(Double(lines.count) * 60)
    }
    add(.groom) { [act($0, "start groomer XQ-1", dry: dry), act($0, "comment XQ-1: Ready: no open questions.", dry: dry)] }
    add(.builderStart) { [phase($0, "XQ-2", "starting", "building"), act($0, "start builder XQ-2 on acme/shop", dry: dry),
                          act($0, "comment XQ-2: Builder started: T3 thread thread:project:\(thread):\(thread)", dry: dry)] }
    add(.ciWait) { [phase($0, "XQ-3", "building", "ci"), act($0, "comment XQ-3: PR ready: https://github.com/acme/shop/pull/7. Waiting for required CI.", dry: dry)] }
    add(.verifyPass) { [phase($0, "XQ-4", "verifying", "approval"), act($0, "comment XQ-4: Verifier PASS and CI green on abc1234.", dry: dry)] }
    add(.verifyFail) { [phase($0, "XQ-5", "verifying", "building"), act($0, "send findings XQ-5", dry: dry), act($0, "move XQ-5 -> Building", dry: dry)] }
    add(.decider) { [phase($0, "XQ-6", "building", "deciding"), act($0, "start decider XQ-6", dry: dry)] }
    add(.ask) { [phase($0, "XQ-7", "building", "asking"), act($0, "move XQ-7 -> Needs Sergio", dry: dry)] }
    add(.merge) { [act($0, "MERGE https://github.com/acme/shop/pull/8 @ def5678", dry: dry), act($0, "comment XQ-8: PR merged: https://github.com/acme/shop/pull/8.", dry: dry)] }
    add(.providerFallback) { [act($0, "continue XQ-9 on claudeAgent", dry: dry)] }
    add(.reviewLoopRound) { [act($0, "comment XQ-10: Verifier: FAIL (send-back 1/2). Round 1: F1 new.", dry: dry)] }
    add(.stageApproval) { [act($0, "comment XQ-11: Stage approved by Sergio at acme/shop@abc1234.", dry: dry)] }
    return lines
}

@Suite struct ShadowCompareTests {
    @Test("T33 noise is not a divergence")
    func noise() {
        let node = log([
            phase(0, "XQ-2", "starting", "building"),
            act(0.1, "start builder XQ-2 on acme/shop"),
            act(0.2, "comment XQ-2: Builder started: T3 thread thread:project:1111-aaaa:2222-bbbb (claude)"),
            act(0.3, "comment XQ-2: builder note at /var/folders/ab/xyz123/T/cf-run-1/out.txt"),
            act(0.4, "settle verifier thread:project:1111-aaaa:3333-cccc"),
        ])
        // Shifted by 20 s, other ids, another temp folder, order shuffled inside the tick, dry run.
        let swift = log([
            act(20.4, "settle verifier thread:project:9999-ffff:8888-eeee", dry: true),
            act(20.3, "comment XQ-2: builder note at /private/var/folders/qq/zz9/T/cf-run-7/out.txt", dry: true),
            act(20.1, "start builder XQ-2 on acme/shop", dry: true),
            act(20.2, "comment XQ-2: Builder started: T3 thread thread:project:9999-ffff:7777-dddd (claude)", dry: true),
            phase(20, "XQ-2", "starting", "building"),
        ])
        let report = compareShadow(node: node, swift: swift, known: "", since: nil, now: noon)
        #expect(report.divergences.isEmpty)
        #expect(report.explained.isEmpty)
        #expect(report.rows.first { $0.transition == .builderStart }?.hits == 1)
        #expect(report.exitStatus == 0)
        #expect(renderShadowReport(report).contains("0 divergences"))
    }

    @Test("T34 a real divergence is reported")
    func realDivergence() {
        let node = log([phase(0, "XQ-3", "ci", "verifying"), act(0.1, "move XQ-3 -> Verifying")])
        let swift = log([phase(5, "XQ-3", "ci", "asking"), act(5.1, "move XQ-3 -> Needs you", dry: true)])
        let report = compareShadow(node: node, swift: swift, known: "", since: nil, now: noon)
        #expect(report.divergences.count == 1)
        let d = report.divergences[0]
        #expect(d.card == "XQ-3")
        #expect(d.tick == noon)
        #expect(d.transition == .ciWait)
        #expect(d.node.contains("move XQ-3 -> Verifying"))
        #expect(d.swift.contains("move XQ-3 -> Needs you"))
        #expect(report.exitStatus == 1)
        let text = renderShadowReport(report)
        #expect(text.contains("XQ-3"))
        #expect(text.contains("move XQ-3 -> Verifying"))
        #expect(text.contains("move XQ-3 -> Needs you"))
    }

    @Test("T35 known differences are explained, not hidden")
    func knownDifference() {
        let node = log([phase(0, "XQ-3", "ci", "verifying"), act(0.1, "move XQ-3 -> Verifying")])
        let swift = log([phase(5, "XQ-3", "ci", "asking"), act(5.1, "move XQ-3 -> Needs you", dry: true)])
        let known = "# reviewed by hand\nXQ-3 CI wait the Swift asks before verifying on purpose\n* merge MERGE lines differ\n"
        let report = compareShadow(node: node, swift: swift, known: known, since: nil, now: noon)
        #expect(report.divergences.isEmpty)
        #expect(report.explained.count == 1)
        #expect(report.explained[0].reason == "the Swift asks before verifying on purpose")
        #expect(report.exitStatus == 0)
        let text = renderShadowReport(report)
        #expect(text.contains("Explained"))
        #expect(text.contains("the Swift asks before verifying on purpose"))
        // A wildcard line explains any card.
        let other = compareShadow(node: node, swift: swift, known: "* ci-wait same reason", since: nil, now: noon)
        #expect(other.explained.count == 1 && other.exitStatus == 0)
    }

    @Test("Events outside the 11 go to other, which never blocks coverage")
    func otherBucket() {
        let node = log(everyTransition() + [#"{"t":"\#(at(5000))","card":"XQ-12","note":"waiting on a lock"}"#])
        let swift = log(everyTransition(dry: true) + [#"{"t":"\#(at(5000))","card":"XQ-12","note":"another note"}"#])
        let report = compareShadow(node: node, swift: swift, known: "", since: nil, now: noon)
        #expect(report.rows.count == 11)
        #expect(report.divergences.map(\.transition) == [.other])
        // The decider's rule: other never blocks PASS, but it is still listed and still exits 1.
        #expect(report.verdict == "PASS")
        #expect(report.exitStatus == 1)
        #expect(renderShadowReport(report).contains("[note] waiting on a lock"))
        let explained = compareShadow(node: node, swift: swift, known: "XQ-12 other notes are free text", since: nil, now: noon)
        #expect(explained.verdict == "PASS" && explained.exitStatus == 0)
    }

    enum Case: String, CaseIterable { case allCovered, mergeMissing, day11 }

    @Test("T36 coverage and verdict", arguments: Case.allCases)
    func coverage(_ c: Case) {
        let skipped: Set<ShadowTransition> = c == .allCovered ? [] : [.merge]
        let node = log(everyTransition(except: skipped, thread: "aaaa"))
        let swift = log(everyTransition(except: skipped, thread: "bbbb", dry: true))
        let since: Date? = c == .day11 ? noon.addingTimeInterval(-10 * 86_400 - 60) : noon.addingTimeInterval(-86_400)
        let report = compareShadow(node: node, swift: swift, known: "", since: since.map { $0.addingTimeInterval(-60) }, now: noon)
        #expect(report.divergences.isEmpty)
        switch c {
        case .allCovered:
            #expect(report.verdict == "PASS")
            #expect(report.rows.allSatisfy { $0.hits == 1 && $0.misses == 0 })
        case .mergeMissing:
            #expect(report.verdict == "NOT YET: merge")
        case .day11:
            #expect(report.verdict == "CAP REACHED (day 11 of 10): Sergio decides")
        }
        #expect(renderShadowReport(report).hasSuffix(report.verdict + "\n"))
    }

    @Test("--since drops older events")
    func since() {
        let node = log([phase(-3_600, "XQ-3", "ci", "verifying"), phase(0, "XQ-4", "verifying", "approval")])
        let swift = log([phase(0, "XQ-4", "verifying", "approval")])
        let report = compareShadow(node: node, swift: swift, known: "", since: noon.addingTimeInterval(-60), now: noon)
        #expect(report.divergences.isEmpty)
        #expect(compareShadow(node: node, swift: swift, known: "", since: nil, now: noon).divergences.count == 1)
    }

    @Test("Transitions sharing a tick each count once, whatever the order")
    func sharedTick() {
        let lines = [
            phase(0, "XQ-4", "verifying", "done"),
            act(0.1, "comment XQ-4: Verifier PASS and CI green on abc1234."),
            act(0.2, "MERGE https://github.com/acme/shop/pull/8 @ def5678"),
            act(0.3, "comment XQ-4: PR merged: https://github.com/acme/shop/pull/8."),
        ]
        let report = compareShadow(node: log(lines), swift: log(lines.reversed()), known: "", since: nil, now: noon)
        #expect(report.divergences.isEmpty)
        #expect(report.rows.first { $0.transition == .verifyPass }?.hits == 1)
        #expect(report.rows.first { $0.transition == .merge }?.hits == 1)
    }

    @Test("A diverging note beside a matching CI step is an other divergence, and a CI rule does not hide it")
    func noteBesideCI() {
        let node = log([phase(0, "XQ-3", "building", "ci"), #"{"t":"\#(at(0.1))","card":"XQ-3","note":"lock held"}"#])
        let swift = log([phase(2, "XQ-3", "building", "ci"), #"{"t":"\#(at(2.1))","card":"XQ-3","note":"lock free"}"#])
        let report = compareShadow(node: node, swift: swift, known: "XQ-3 CI wait expected", since: nil, now: noon)
        #expect(report.rows.first { $0.transition == .ciWait }?.hits == 1)
        #expect(report.divergences.map(\.transition) == [.other])
        #expect(report.exitStatus == 1)
    }

    @Test("A Merge with no card takes the card that names its PR in the same tick")
    func mergeCard() {
        let node = log([act(0, "MERGE https://github.com/acme/shop/pull/8 @ def5678"), act(0.1, "comment XQ-8: PR merged: https://github.com/acme/shop/pull/8.")])
        let swift = log([act(0, "comment XQ-8: PR merged: https://github.com/acme/shop/pull/8.")])
        let report = compareShadow(node: node, swift: swift, known: "", since: nil, now: noon)
        #expect(report.divergences.map(\.card) == ["XQ-8"])
        #expect(compareShadow(node: node, swift: swift, known: "XQ-8 merge the Swift leaves merging to gh", since: nil, now: noon).exitStatus == 0)
    }

    @Test("Pairing keeps the match when one side skipped a tick, and across the --since cut")
    func pairing() {
        let node = log([act(0, "start builder XQ-2 on acme/shop"), act(30, "start verifier XQ-2")])
        let swift = log([act(30, "start verifier XQ-2")])
        let report = compareShadow(node: node, swift: swift, known: "", since: nil, now: noon)
        #expect(report.divergences.count == 1)
        #expect(report.divergences.first?.transition == .builderStart)
        #expect(report.rows.first { $0.transition == .ciWait }?.hits == 1)
        // Ticks at 0/30 on one side and 10/24 on the other still pair one to one.
        let a = log([act(0, "start builder XQ-2 on acme/shop"), act(30, "start verifier XQ-2")])
        let b = log([act(10, "start builder XQ-2 on acme/shop"), act(24, "start verifier XQ-2")])
        #expect(compareShadow(node: a, swift: b, known: "", since: nil, now: noon).divergences.isEmpty)
        // The same event 5 s apart, with --since between them.
        let c = log([act(0, "start verifier XQ-2")]), d = log([act(5, "start verifier XQ-2")])
        #expect(compareShadow(node: c, swift: d, known: "", since: noon.addingTimeInterval(2), now: noon).divergences.isEmpty)
    }

    @Test("Acts are classified by their format, not by any word in them")
    func classification() {
        #expect(actTransition("stop XQ-1: local stage still running") == .other)
        #expect(actTransition("comment XQ-1: Stage approved by Sergio at acme/shop@abc1234.") == .stageApproval)
        #expect(actTransition("comment XQ-1: builder note about the Round 2 table") == .other)
        #expect(actTransition("comment XQ-1: Verifier: FAIL (send-back 1/2). Round 1: F1 new.") == .reviewLoopRound)
    }

    @Test("A known line needs a reason, and any whitespace separates it")
    func knownLines() {
        #expect(knownDifferences("XQ-1 CI wait").isEmpty)
        #expect(knownDifferences("XQ-1 ci-wait").isEmpty)
        let tabbed = knownDifferences("XQ-1\tCI wait\tthe Swift is stricter")
        #expect(tabbed.count == 1 && tabbed.first?.transition == .ciWait && tabbed.first?.reason == "the Swift is stricter")
    }

    @Test("Normalizing hides thread ids and temp paths, and keeps other ids")
    func normalizing() {
        #expect(normalized("settle builder thread:project/abc:def/1") == normalized("settle builder thread:project/xyz:uvw/2"))
        #expect(normalized(#"log at "/var/folders/ab/c d/T/run 1/out.txt" saved"#) == normalized(#"log at "/private/var/folders/zz/q/T/run 9/x.txt" saved"#))
        #expect(normalized("retry target 3f2b1c4d-0000-4000-8000-000000000001") != normalized("retry target 3f2b1c4d-0000-4000-8000-000000000002"))
    }

    @Test("Other events keep their kind and content")
    func otherKinds() {
        let structured = log([#"{"t":"\#(at(0))","card":"XQ-1","error":{"code":7,"text":"boom"}}"#])
        let report = compareShadow(node: structured, swift: log([]), known: "", since: nil, now: noon)
        #expect(report.divergences.count == 1)
        let a = log([act(0, "note stage paused")]), b = log([#"{"t":"\#(at(0))","note":"stage paused"}"#])
        #expect(compareShadow(node: a, swift: b, known: "", since: nil, now: noon).divergences.count >= 1)
    }

    @Test("--since takes ISO dates with an offset")
    func sinceDates() {
        #expect(shadowDate("2026-12-08T12:00:00Z") == noon)
        #expect(shadowDate("2026-12-08T09:00:00-03:00") == noon)
        #expect(shadowDate("2026-12-08T12:00:00.000+00:00") == noon)
        #expect(shadowDate("yesterday") == nil)
    }

    @Test("Other is reported apart; only alternatives of one phase change share a divergence")
    func otherApart() {
        // A note only the Swift wrote is not hidden by a CI rule.
        let a = log([phase(0, "XQ-3", "building", "ci")])
        let b = log([phase(1, "XQ-3", "building", "ci"), #"{"t":"\#(at(1.1))","card":"XQ-3","note":"held"}"#])
        let r1 = compareShadow(node: a, swift: b, known: "XQ-3 CI wait expected", since: nil, now: noon)
        #expect(r1.divergences.map(\.transition) == [.other])
        #expect(r1.exitStatus == 1)
        // A note only the Node wrote does not swallow a merge only the Swift did.
        let c = log([#"{"t":"\#(at(0))","card":"XQ-8","note":"held"}"#])
        let d = log([act(1, "comment XQ-8: PR merged: https://github.com/acme/shop/pull/8.")])
        let r2 = compareShadow(node: c, swift: d, known: "", since: nil, now: noon)
        #expect(Set(r2.divergences.map(\.transition)) == [.merge, .other])
        #expect(r2.verdict != "PASS")
    }

    @Test("Pairs inside the window win over an event before --since, and a miss does not erase a later hit")
    func windowAndTicks() {
        let node = log([act(-20, "start verifier XQ-2"), act(5, "start verifier XQ-2")])
        let swift = log([act(5, "start verifier XQ-2")])
        let r = compareShadow(node: node, swift: swift, known: "", since: noon, now: noon)
        #expect(r.divergences.isEmpty)
        #expect(r.rows.first { $0.transition == .ciWait }?.hits == 1)
        // A miss at 0 and a hit at 30 on the same transition.
        let a = log([act(0, "start verifier XQ-2"), act(30, "comment XQ-2: CI green on abc1234.")])
        let b = log([act(30, "comment XQ-2: CI green on abc1234.")])
        let r2 = compareShadow(node: a, swift: b, known: "", since: nil, now: noon)
        #expect(r2.divergences.count == 1)
        #expect(r2.rows.first { $0.transition == .ciWait }?.hits == 1)
    }

    @Test("Both sides' PR links give a MERGE its card")
    func mergeCardBothSides() {
        let node = log([act(0, "MERGE https://github.com/acme/shop/pull/8 @ def5678"), act(0.1, "comment XQ-8: PR merged: https://github.com/acme/shop/pull/8.")])
        let swift = log([act(0, "MERGE https://github.com/acme/shop/pull/8 @ def5678")])
        let r = compareShadow(node: node, swift: swift, known: "", since: nil, now: noon)
        #expect(r.divergences.map(\.card) == ["XQ-8"])
        #expect(compareShadow(node: node, swift: swift, known: "XQ-8 merge the Swift writes no merged comment", since: nil, now: noon).exitStatus == 0)
    }

    @Test("Structured values are normalized before they are serialized")
    func structuredPaths() {
        let a = log([#"{"t":"\#(at(0))","card":"XQ-1","error":{"path":"/tmp/node dir/out.txt","code":7}}"#])
        let b = log([#"{"t":"\#(at(0))","card":"XQ-1","error":{"path":"/tmp/swift-run/out.txt","code":7}}"#])
        #expect(compareShadow(node: a, swift: b, known: "", since: nil, now: noon).divergences.isEmpty)
    }

    @Test("The kind of event and the JSON type of its value are part of the comparison")
    func kindsAndTypes() {
        let a = log([act(0, "[note] stage paused")]), b = log([#"{"t":"\#(at(0))","note":"stage paused"}"#])
        #expect(!compareShadow(node: a, swift: b, known: "", since: nil, now: noon).divergences.isEmpty)
        let c = log([#"{"t":"\#(at(0))","error":7}"#]), d = log([#"{"t":"\#(at(0))","error":"7"}"#])
        #expect(!compareShadow(node: c, swift: d, known: "", since: nil, now: noon).divergences.isEmpty)
    }

    @Test("Asking to approve a stage is an ask; only the approval covers stage approval")
    func stageAsk() {
        #expect(actTransition("comment XQ-11: Sergio ask: Approve the local stage of Shop? The note above has the link.") == .ask)
        #expect(actTransition("comment XQ-11: Stage approved by Sergio at acme/shop@abc1234.") == .stageApproval)
    }
}
