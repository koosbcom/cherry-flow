import Foundation
import Testing
@testable import CherryCore

// CF-379: the Node dispatcher's mergeongreen.test.mjs. mergeOnGreen counts only for a repo a business lists, at any path or size.
// Repos are invented: org2/deals is the merge-on-green repo of flowConfig().

@Suite struct DispatcherMergeOnGreenTests {
    @Test("N mergeongreen.test.mjs mergeOnGreen applies to ORG2/deals only, any path or size")
    func mergeOnGreenOnlyForItsRepo() {
        let policy = flowConfig().autoMergePolicy
        let rc = DispatcherRepoRules(level: .c, autoMerge: false, mergeOnGreen: true)
        #expect(DispatcherCore.autoMergeAllowed("org2/deals", rc, policy: policy))
        #expect(DispatcherCore.autoMergeAllowed("ORG2/deals", rc, policy: policy))
        #expect(!DispatcherCore.autoMergeAllowed("acme/infra", rc, policy: policy))
        #expect(!DispatcherCore.autoMergeAllowed("gamma/text", rc, policy: policy))
        let pr = PRInfo(changedFiles: 1, files: [PRFile(path: "infra/terraform/a.tf", additions: 900, deletions: 0)])
        let risk = DispatcherCore.scoreRisk(pr, rc, RiskRules(protectedPaths: [#"\.tf$"#]), repo: "org2/deals", policy: policy)
        #expect(risk.autoMerge)
    }
}
