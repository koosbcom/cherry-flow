import Foundation
import Testing
@testable import CherryCore

@Suite struct PrefilledSheetTests {
    private func repo(_ readme: String?, github: String? = nil, checks: [String]? = [], limited: Bool = false) -> DetectedRepo {
        DetectedRepo(folder: "/dev/orchard", github: github, isGit: true, requiredChecks: checks, planLimited: limited,
                     excerpts: readme.map { "README.md:\n" + $0 })
    }

    @Test("The sheet arrives filled: purpose from the README, risks from detection, safe default rules")
    func prefilled() {
        let readme = "# Orchard\n\n[![build](x)](y)\n\nOrchard tracks fruit trees and tells the grower when to prune each one.\n\n## Install\n..."
        let s = draftSheet(name: "Orchard", detected: [repo(readme)], existing: ExistingProject(), owner: "me")
        #expect(s.purpose == "Orchard tracks fruit trees and tells the grower when to prune each one.")
        #expect(s.risk.contains("me/orchard is new on GitHub"))
        #expect(s.repos.first?.repoRules == defaultRepoRules)
        #expect(s.repos.first?.verifierRules == defaultVerifierRules)
    }

    @Test("No README: no made-up purpose; a plan-limited repo says CI isn't enforced")
    func noReadme() {
        let s = draftSheet(name: "Orchard", detected: [repo(nil, github: "me/orchard", checks: nil, limited: true)], existing: ExistingProject(), owner: "me")
        #expect(s.purpose.isEmpty)
        #expect(s.risk.contains("can't require checks"))
    }

    @Test("The default rules only add limits: no loosening warning, no secret")
    func defaultsAreQuiet() {
        #expect(ruleWarnings(defaultRepoRules + "\n" + defaultVerifierRules).isEmpty)
        #expect(ruleSecrets(defaultRepoRules + "\n" + defaultVerifierRules).isEmpty)
    }

    @Test("The interviewer drafts in one reply, with what to confirm in check")
    func draftsWithChecks() {
        let p = projectInterviewPrompt(sheet: ProjectSheet(name: "Orchard", business: "orchard"), detected: [])
        #expect(p.contains("Do not ask questions"))
        let r = "\(replyStart)\n{\"propose\":{\"purpose\":\"A tool.\",\"risk\":\"- Lost data.\",\"rules\":{},\"stages\":[\"prod\"],\"check\":[\"Is there a staging environment?\",\"\"]}}\n\(replyEnd)"
        guard case .propose(_, _, _, _, _, _, let checks)? = parseProjectTurn(r) else { Issue.record("not a proposal"); return }
        #expect(checks == ["Is there a staging environment?"])
        let noCheck = "\(replyStart)\n{\"propose\":{\"purpose\":\"A tool.\",\"risk\":\"\",\"rules\":{},\"stages\":[\"prod\"]}}\n\(replyEnd)"
        guard case .propose(_, _, _, _, _, _, let none)? = parseProjectTurn(noCheck) else { Issue.record("not a proposal"); return }
        #expect(none.isEmpty)
    }
}
