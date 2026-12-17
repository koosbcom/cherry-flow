import Foundation

// CF-379: the merge half of the Node dispatcher's lib/engine.mjs, as it ran before the cherry-risk hook (that hook comes with its
// own card behind a scorer protocol, CF-381 in DispatcherRisk.swift): after a PASS the PR merges only at the head the verifier read, and only where dispatcher.json
// allows it; everything else waits for the owner to merge it on GitHub.

extension DispatcherEngine {
    /// The risk settings scoreRisk reads, from dispatcher.json.
    var riskRules: RiskRules {
        RiskRules(protectedPaths: config.protectedPaths, testPaths: config.testPaths, maxDiffLines: config.maxDiffLines)
    }

    /// After a verifier PASS: merge when the rules allow it, else ask the owner to merge it. A PASS counts only for the head it
    /// verified; a PR whose head moved is verified again.
    func passed(_ card: inout BoardCard, _ s: inout DispatcherCardRecord) async throws {
        let url = s.pr ?? ""
        let pr = try await gh.pr(url)
        if try await prClosed(&card, &s, pr) { return }
        if !(try await prGuard(&card, &s, pr)) { return }
        if pr.headSha != s.verifiedHead {
            return try await reverify(&card, &s, "Head moved after verification (\(short(s.verifiedHead)) -> \(short(pr.headSha)))")
        }
        let rc = repoSettings(of: s), head = pr.headSha
        // A PR into a feature branch merges once reviewed and green, whatever the repo's level; the base is still guarded by the
        // promote PR, which goes through the repo's own gate.
        if let base = s.base, base.hasPrefix("feature/") {
            let c = DispatcherCore.ciState(try await gh.checks(url, requiredOnly: false))
            if c == .pass || c == .none {
                _ = try await act("MERGE \(url) @ \(short(head)) into \(base)") { try await gh.merge(url, head: head, method: .merge) }
                return try await finish(&card, &s, "Verifier PASS. Merged \(url) into \(base) at \(short(head)) (merge commit).")
            }
        }
        let policy = config.autoMergePolicy
        let risk = DispatcherCore.scoreRisk(pr, rc.rules, riskRules, repo: s.repo, policy: policy)
        s.level = risk.level
        var riskSuffix = ""
        if let scorer = riskScorer {
            // CF-381: with cherry-risk, its rating and gate decide the merge instead of the level and mergeOnGreen rules.
            switch try await riskGate(&card, &s, pr, scorer) {
            case .merged, .waiting: return
            case .ask(let suffix): riskSuffix = suffix
            }
        } else if rc.rules.mergeOnGreen {
            if try await mergeIfGreen(&card, &s, pr) { return }
        } else if risk.autoMerge, DispatcherCore.autoMergeAllowed(s.repo, rc.rules, policy: policy),
                  DispatcherCore.ciState(try await gh.checks(url, requiredOnly: true)) == .pass {
            _ = try await act("MERGE \(url) @ \(short(head))") { try await gh.merge(url, head: head, method: .squash) }
            return try await finish(&card, &s, "Verifier PASS, level A, CI green. Merged \(url) at \(short(head)).")
        }
        try await moveTo(&card, .needsYou)
        let all = DispatcherCore.ciState(try await gh.checks(url, requiredOnly: false))
        let reasons = risk.reasons.isEmpty ? "" : " (\(risk.reasons.joined(separator: "; ")))"
        try await say(card, "\(owner) ask: approve to ship. Verifier PASS on \(short(head)); all checks: \(all.rawValue). Level \(risk.level.rawValue)\(reasons).\nTo ship: merge \(url) yourself on GitHub. I close the card when it merges. If the head changes first, I re-verify.\(riskSuffix)")
        s.askAt = now; s.head = head; enter(&s, .approval)
    }

    /// mergeOnGreen repos: every check on the PR, not only the required ones, must be green, the repo's gate job included (it
    /// reports only after the jobs it depends on). A merge commit, so locked commit SHAs stay reachable. True when it merged.
    func mergeIfGreen(_ card: inout BoardCard, _ s: inout DispatcherCardRecord, _ pr: PRInfo) async throws -> Bool {
        let rc = repoSettings(of: s), url = s.pr ?? ""
        guard DispatcherCore.autoMergeAllowed(s.repo, rc.rules, policy: config.autoMergePolicy), !pr.isDraft, pr.headSha == s.verifiedHead else { return false }
        let checks = try await gh.checks(url, requiredOnly: false)
        if DispatcherCore.ciState(checks) != .pass { return false }
        if let gate = rc.mergeGate, !checks.contains(where: { $0.name == gate && $0.bucket == "pass" }) { return false }
        let head = pr.headSha
        _ = try await act("MERGE \(url) @ \(short(head))") { try await gh.merge(url, head: head, method: .merge) }
        try await finish(&card, &s, "Verifier PASS and every check green. Merged \(url) at \(short(head)) (merge commit).")
        return true
    }

    /// Waits for the owner to merge on GitHub. Card comments never approve a merge. A new head is verified again.
    func approval(_ card: inout BoardCard, _ s: inout DispatcherCardRecord) async throws {
        let pr = try await gh.pr(s.pr ?? "")
        if try await prClosed(&card, &s, pr) { return }
        if pr.headSha != s.head { return try await reverify(&card, &s, "Head changed to \(short(pr.headSha)) while waiting for approval") }
        if let scorer = riskScorer { _ = try await riskGate(&card, &s, pr, scorer) }
        else if repoSettings(of: s).rules.mergeOnGreen { _ = try await mergeIfGreen(&card, &s, pr) }
    }
}
