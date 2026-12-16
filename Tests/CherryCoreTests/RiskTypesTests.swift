import Foundation
import Testing
@testable import CherryCore

@Suite struct RiskTypesTests {
    @Test("state files round-trip") func stateRoundTrip() throws {
        let verdict = JudgeVerdict(blastRadius: .small, door: .twoWay, why: "Only a label changes",
                                   evidence: [JudgeEvidence(file: "src/app.ts", line: 12, note: "copy only")])
        let state = RiskState(
            pauses: ["ACME/web": RiskPause(at: ago(30), pr: 7, revertPr: 8)],
            comments: ["https://github.com/ACME/web/pull/7": RiskComment(id: 42, bodyHash: "abc123", head: "deadbeef")],
            judgeCache: ["ACME/web#7@deadbeef": .ok(verdict), "ACME/web#9@cafe": .failed("timeout")],
            branchUpdated: ["https://github.com/ACME/web/pull/7": "deadbeef"])
        let data = try riskJSONEncoder().encode(state)
        let back = try riskJSONDecoder().decode(RiskState.self, from: data)
        #expect(back == state)
        #expect(String(decoding: data, as: UTF8.self).contains("\"2026-12-08T11:30:00Z\""))
    }

    @Test("empty state decodes") func emptyState() throws {
        let state = try riskJSONDecoder().decode(RiskState.self, from: json("{}"))
        #expect(state == RiskState())
        #expect(state.pauses.isEmpty && state.comments.isEmpty && state.judgeCache.isEmpty && state.branchUpdated.isEmpty)
    }

    @Test("locks and log lines encode") func locksAndLog() throws {
        let locks = try riskJSONDecoder().decode(AutoMergeLocks.self, from: json(#"{"acme/api":"reason"}"#))
        #expect(locks == ["acme/api": "reason"])

        let rating = RiskLogRating(radius: .small, door: .twoWay)
        let line = RiskLogLine(
            at: noon, card: "XX-1", repo: "ACME/web", pr: 7, title: "Fix a label", head: "deadbeef", base: "main",
            rulesVersion: RISK_RULES_VERSION, kinds: [.runtime], hardBlocks: [], rule: rating,
            judge: RiskLogJudge(status: "ok", provider: "fake", model: "fake-1", radius: .small, door: .twoWay, cacheHit: false),
            final: rating, reviewEffort: DiffEffort(nonTestLines: 4, files: 1), mergeReaches: .nothing,
            checks: RiskLogChecks(count: 2, state: "pass"), decision: .merged, reasons: [], mergeSha: "feedface")
        let data = try riskJSONEncoder().encode(line)
        let text = String(decoding: data, as: UTF8.self)
        #expect(text.contains(#""decision":"merged""#))
        #expect(text.contains(#""at":"2026-12-08T12:00:00Z""#))
        #expect(!text.contains("\n"))
        #expect(try riskJSONDecoder().decode(RiskLogLine.self, from: data) == line)
    }

    @Test("ratings are ordered") func ordering() throws {
        #expect(Radius.small < .medium && Radius.medium < .large)
        #expect(Door.twoWay < .hardToUndo && Door.hardToUndo < .oneWay)
        let enc = riskJSONEncoder()
        #expect(String(decoding: try enc.encode(Door.oneWay), as: UTF8.self) == #""one-way""#)
        #expect(String(decoding: try enc.encode(Door.hardToUndo), as: UTF8.self) == #""hard-to-undo""#)
        #expect(String(decoding: try enc.encode(RiskLanguage.ptBR), as: UTF8.self) == #""pt-BR""#)
        #expect(String(decoding: try enc.encode(RiskDecision.eligibleWaiting), as: UTF8.self) == #""eligible-waiting""#)
        #expect(FileKind.ci.isHardBlock && FileKind.migration.isHardBlock && !FileKind.runtime.isHardBlock && !FileKind.schema.isHardBlock)
    }

    @Test("pause until resumed") func pause() {
        let p = RiskPause(at: noon, pr: 7, revertPr: 8)
        #expect(pauseActive(p, resumedAt: nil))
        #expect(!pauseActive(p, resumedAt: noon.addingTimeInterval(60)))
        #expect(pauseActive(p, resumedAt: ago(5)))
        #expect(!pauseActive(nil, resumedAt: nil))
    }

    @Test("pause decision survives a save") func pauseSurvivesSave() throws {
        let p = RiskPause(at: noon.addingTimeInterval(0.75), pr: 7, revertPr: 8)
        let resumed = noon.addingTimeInterval(0.25)
        #expect(pauseActive(p, resumedAt: resumed))
        let data = try riskJSONEncoder().encode(RiskState(pauses: ["ACME/web": p]))
        #expect(String(decoding: data, as: UTF8.self).contains("\"2026-12-08T12:00:01Z\""))
        let back = try riskJSONDecoder().decode(RiskState.self, from: data)
        #expect(back.pauses["ACME/web"] == p)
        #expect(pauseActive(back.pauses["ACME/web"], resumedAt: resumed))
        #expect(!pauseActive(back.pauses["ACME/web"], resumedAt: noon.addingTimeInterval(1)))
        #expect(pauseActive(p, resumedAt: ago(1)))
    }
}
