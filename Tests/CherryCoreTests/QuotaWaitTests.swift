import Foundation
import Testing
@testable import CherryCore

@Suite struct QuotaWaitTests {
    @Test("S4 waits until the first provider resets only when all are depleted")
    func earliestReset() {
        let claude = ModelPick(provider: "claudeAgent", model: "sonnet")
        let codex = ModelPick(provider: "codex", model: "default")
        let chain = [claude, codex]
        let twoPM = noon + 2 * 3600
        let threePM = noon + 3 * 3600
        let both = [claude.provider: twoPM, codex.provider: threePM]
        #expect(quotaWait(chain: chain, depletedUntil: both, now: noon) == twoPM)
        #expect(quotaWait(chain: chain, depletedUntil: [claude.provider: twoPM], now: noon) == nil)
        #expect(quotaWait(chain: chain, depletedUntil: both, now: twoPM) == nil)
        #expect(quotaWait(chain: chain, depletedUntil: both, now: twoPM + 1) == nil)
        #expect(quotaWait(chain: [], depletedUntil: both, now: noon) == nil)
    }
}
