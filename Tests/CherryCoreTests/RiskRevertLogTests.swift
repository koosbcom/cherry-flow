import Foundation
import Testing
@testable import CherryCore

@Suite struct RiskRevertLogTests {
    private func line(pr: Int, title: String = "Fix a label", decision: RiskDecision, head: String = "deadbeef",
                      mergeSha: String? = nil, repo: String = "ACME/web", at: Date = noon) -> RiskLogLine {
        let rating = RiskLogRating(radius: .small, door: .twoWay)
        return RiskLogLine(
            at: at, card: "XX-1", repo: repo, pr: pr, title: title, head: head, base: "main",
            kinds: [.runtime], hardBlocks: [], rule: rating, judge: RiskLogJudge(status: "ok"), final: rating,
            reviewEffort: DiffEffort(nonTestLines: 4, files: 1), mergeReaches: .nothing,
            checks: RiskLogChecks(count: 2, state: "pass"), decision: decision, reasons: ["small change"], mergeSha: mergeSha)
    }

    private func revert(_ number: Int = 20, title: String = "Revert something", body: String) -> MergedPR {
        MergedPR(number: number, title: title, body: body, mergedAt: noon)
    }

    private func tempLog() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("risk-log-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("risk-log.jsonl")
    }

    private func lines(_ url: URL) throws -> [String] {
        try String(contentsOf: url, encoding: .utf8).split(separator: "\n").map(String.init)
    }

    @Test("revert by commit body") func revertByCommit() {
        let merges = [line(pr: 7, decision: .merged, mergeSha: "abc1234def5678901234567890abcdef12345678")]
        let hit = isRevertOf(revert(body: "This reverts commit abc1234def.\n\nBroke the build."), autoMerges: merges)
        #expect(hit?.pr == 7)
        #expect(hit?.sha == "abc1234def5678901234567890abcdef12345678")
        #expect(isRevertOf(revert(body: "This reverts commit abc123."), autoMerges: merges) == nil)
        #expect(isRevertOf(revert(body: "This reverts commit 0000000def."), autoMerges: merges) == nil)
    }

    @Test("revert by PR reference") func revertByReference() {
        let merges = [line(pr: 12, title: "Add dark mode", decision: .merged, mergeSha: "1111111aaaa")]
        let hit = isRevertOf(revert(body: "Reverts ACME/web#12"), autoMerges: merges)
        #expect(hit?.pr == 12)
        #expect(hit?.sha == "1111111aaaa")
        #expect(isRevertOf(revert(body: "Reverts ACME/web#13"), autoMerges: merges) == nil)
        #expect(isRevertOf(revert(body: "Reverts ACME/other#12"), autoMerges: merges) == nil)
    }

    @Test("title-only revert needs a known title") func revertByTitle() {
        let merges = [line(pr: 12, title: "Fix a label", decision: .merged, mergeSha: "2222222bbbb")]
        #expect(isRevertOf(revert(title: "Revert \"Add dark mode\"", body: ""), autoMerges: merges) == nil)
        let hit = isRevertOf(revert(title: "Revert \"Fix a label\"", body: ""), autoMerges: merges)
        #expect(hit?.pr == 12)
        #expect(hit?.sha == "2222222bbbb")
        // A PR that was only evaluated, never auto-merged, is not a match.
        let waiting = [line(pr: 12, title: "Add dark mode", decision: .eligibleWaiting)]
        #expect(isRevertOf(revert(title: "Revert \"Add dark mode\"", body: "Reverts ACME/web#12"), autoMerges: waiting) == nil)
    }

    @Test("one log line per decision") func oneLinePerDecision() throws {
        let url = tempLog()
        #expect(try appendRiskLog(line(pr: 7, decision: .eligibleWaiting), to: url))
        #expect(try !appendRiskLog(line(pr: 7, decision: .eligibleWaiting, at: ago(-5)), to: url))
        #expect(try lines(url).count == 1)
        // Another PR keeps its own history.
        #expect(try appendRiskLog(line(pr: 8, decision: .eligibleWaiting), to: url))
        #expect(try appendRiskLog(line(pr: 7, decision: .notEligible), to: url))
        #expect(try lines(url).count == 3)
        #expect(readRiskLog(url).map(\.decision) == [.eligibleWaiting, .eligibleWaiting, .notEligible])
    }

    @Test("merged line has head and mergeSha") func mergedLine() throws {
        let url = tempLog()
        let merged = line(pr: 7, decision: .merged, head: "cafe1234", mergeSha: "feedface99")
        #expect(try appendRiskLog(merged, to: url))
        #expect(try appendRiskLog(merged, to: url))
        let text = try lines(url)
        #expect(text.count == 2)
        let first = text[0]
        #expect(first.contains(#""head":"cafe1234""#))
        #expect(first.contains(#""mergeSha":"feedface99""#))
        #expect(first.contains(#""decision":"merged""#))
        let object = try JSONSerialization.jsonObject(with: Data(first.utf8)) as? [String: Any]
        let keys = Set(object?.keys.map { $0 } ?? [])
        #expect(!keys.contains("diff") && !keys.contains("patch"))
        #expect(!first.contains("@@ "))
        #expect(readRiskLog(url).first == merged)
    }

    @Test("broken log line is skipped") func brokenLine() throws {
        let url = tempLog()
        #expect(try appendRiskLog(line(pr: 7, decision: .eligibleWaiting), to: url))
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("{\"at\":\"2026-12-08T12:00:00Z\",\"pr\":\n".utf8))
        try handle.close()
        #expect(try appendRiskLog(line(pr: 8, decision: .merged, mergeSha: "abcdef1"), to: url))
        let read = readRiskLog(url)
        #expect(read.map(\.pr) == [7, 8])
        #expect(readRiskLog(tempLog()).isEmpty)
    }
}
