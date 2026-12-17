import Foundation

// CF-379: the verify half of the Node dispatcher's lib/engine.mjs: the verifier's verdict, send-backs with their cap, the decider
// that answers builder questions and stuck cards, the owner's "override:" and the re-verify when a head moves. CF-380: the review
// ledger of repos with `converge` lives in DispatcherEngine+Review.swift and is called from here. Names follow the Node ones.

extension DispatcherEngine {
    /// The verifier's thread: a PASS goes to the merge gate, a FAIL back to the builder until the cap, anything else to the owner.
    mutating func verifying(_ card: inout BoardCard, _ s: inout DispatcherCardRecord) async throws {
        let pr = try await gh.pr(s.pr ?? "")
        if try await prClosed(&card, &s, pr) { return }
        let verifier = s.verifier ?? ""
        let st = try await t3.status(verifier)
        if try await threadTrouble(&card, &s, verifier, st, "Verifier") { return }
        if !DispatcherCore.threadFinished(st, since: s.phaseAt) { return try await aged(&card, &s) }
        let full = try await t3.read(verifier), v = DispatcherCore.parseVerdict(full)
        _ = try await act("settle verifier \(verifier)") { try await t3.settle(verifier) }
        switch v {
        case .fail(let findings) where conv(s):
            try await convergeFail(&card, &s, findings, full)
        case .fail(let findings):
            if s.sendBacks >= maxSendBacks {
                let ask = "Verifier failed it \(s.sendBacks + 1) times. Decide what the builder should do in one last round, or escalate."
                if s.extraRoundUsed != true {
                    s.extraRoundUsed = true
                    return try await decide(&card, &s, ask, DispatcherResume(to: .building, extraRound: true), kind: "stuck", findings: findings.jsSlice(4000))
                }
                return try await needOwner(&card, &s, "Verifier failed it \(s.sendBacks + 1) times, after a decider round. Latest findings:\n\(findings.jsSlice(1500))")
            }
            let builder = s.builder ?? "", text = try prompt("findings", ["findings": findings, "pr_url": s.pr ?? ""], business: s.business)
            _ = try await act("send findings \(s.shortLink)") { try await t3.send(builder, text) }
            s.sendBacks += 1
            enter(&s, .building); try await moveTo(&card, .building)
            try await say(card, "Verifier: FAIL (send-back \(s.sendBacks)/\(maxSendBacks)). Findings sent to builder:\n\(findings.jsSlice(1200))")
        case .pass(let findings):
            if conv(s) { try await convergePass(&card, &s, findings) }
            try await passed(&card, &s)
        case .ambiguous, .none:
            let what = v == .ambiguous ? "more than one VERDICT line" : "no VERDICT line"
            try await needOwner(&card, &s, "Verifier gave \(what) (thread \(verifier)). Reply anything to re-run verification.", DispatcherResume(to: .ci))
        }
    }

    /// A question for the decider: a fresh thread that answers under the authority in dispatcher.json. It never merges or approves
    /// a merge. Without a decider, or past `maxDecisions` on this card, the owner answers.
    func decide(_ card: inout BoardCard, _ s: inout DispatcherCardRecord, _ ask: String, _ resume: DispatcherResume,
                kind: String = "question", findings: String = "") async throws {
        let rc = repoSettings(of: s)
        // Rulings on a ledger (disputes, drift) have their own cap, so they never use up the rounds for builder questions.
        let ruling = rc.converge && (kind == "dispute" || kind == "drift")
        guard let decider = rc.decider, startsStopped == nil, ruling ? (s.rulings ?? 0) < rc.maxRulings : (s.decisions ?? 0) < maxDecisions else {
            return try await needOwner(&card, &s, ask, resume)
        }
        let who = rc.roles.flatMap { providers().pick(.decider, $0) } ?? decider.t3
        let decisions = await decisionsOf(card)
        let text = withRules(rc, try prompt("decider", [
            "card_url": cardURL(card.id), "card_title": card.title, "card_desc": card.desc, "repo": s.repo, "pr_url": s.pr ?? "none yet",
            "authority": try authorityText(rc), "kind": kind, "ask": ask, "findings": findings, "decisions": decisions,
        ], business: s.business)) + (rc.converge && !(s.ledger ?? []).isEmpty ? "\n\n" + (try prompt("deciderLedger", business: s.business)) : "")
        let start = T3Start(project: rc.t3Project ?? "", title: "DSP \(s.shortLink) decide", prompt: text, pick: who)
        guard let tid = try await act("start decider \(s.shortLink)", { try await t3.start(start) }) else { return }
        if ruling { s.rulings = (s.rulings ?? 0) + 1 } else { s.decisions = (s.decisions ?? 0) + 1 }
        s.decision = DispatcherDecision(thread: tid, ask: ask, resume: resume, kind: kind, findings: findings)
        enter(&s, .deciding)
        try await say(card, "Decider started on: \(ask.jsSlice(300)) (T3 thread \(tid)).")
    }

    /// Reads the decider's DECISION or ESCALATE line once it finished. A CI that stayed red takes RERUN, RESCOPE, DISCARD or a fix.
    mutating func deciding(_ card: inout BoardCard, _ s: inout DispatcherCardRecord) async throws {
        guard let d = s.decision else { return try await needOwner(&card, &s, "The decider's thread was lost. Reply with what the builder should do.") }
        let st = try await t3.status(d.thread)
        var memory = s.limit
        let hit = await providers().ranOut(d.thread, st, memory: &memory)
        s.limit = memory
        if let hit {
            // The same question goes to a decider on another provider; it does not count as a new one.
            let from = try await t3.models(d.thread).provider
            if !hit.back { state.depleted[from] = hit.until }
            if repoSettings(of: s).roles.flatMap({ providers().pick(.decider, $0) }) != nil {
                _ = try await act("settle decider \(d.thread)") { try await t3.settle(d.thread) }
                if repoSettings(of: s).converge && (d.kind == "dispute" || d.kind == "drift") { s.rulings = max(0, (s.rulings ?? 0) - 1) }
                else { s.decisions = max(0, (s.decisions ?? 0) - 1) }
                return try await decide(&card, &s, d.ask, d.resume, kind: d.kind, findings: d.findings)
            }
        }
        if case .failed = st, s.firstTurnRetried[d.thread] != true {
            s.firstTurnRetried[d.thread] = true
            let again = try prompt("decideRetry")
            _ = try await act("first-turn resend decider \(s.shortLink)") { try await t3.send(d.thread, again) }
            s.phaseAt = now; return
        }
        let broken: String? = switch st {
        case .failed(let e): e.isEmpty ? "error" : e
        case .waiting: "waiting"
        case .limit: "limit"
        default: DispatcherCore.isLimit(st) ? "limit" : nil
        }
        if let broken { return try await needOwner(&card, &s, "\(d.ask) (decider could not run: \(broken))", d.resume) }
        if !DispatcherCore.threadFinished(st, since: s.phaseAt) { return try await aged(&card, &s) }
        let out = DispatcherCore.parseDecision(try await t3.read(d.thread))
        _ = try await act("settle decider \(d.thread)") { try await t3.settle(d.thread) }
        let who = "the decider (acting under the authority \(owner) gave it)"
        guard case .decision(let text) = out else {
            var why = "decider gave no DECISION or ESCALATE line"
            if case .escalate(let e) = out { why = e }
            return try await needOwner(&card, &s, "\(d.ask)\nDecider escalated: \(why.jsSlice(800))", d.resume)
        }
        // Rulings on the review ledger (DROP / KEEP lines) come before the decision, for repos with converge.
        let rulings = d.resume.ci != true && conv(s) && !(s.ledger ?? []).isEmpty ? applyRulings(&s, try await t3.read(d.thread)) : ""
        let id = card.id, logged = mask("Decider | \(d.ask.jsSlice(300))\n\(rulings)Decision: \(text.jsSlice(1500))\n\(owner): comment \"override: <your call>\" here to change it.")
        _ = try await act("comment \(id): decider decision") { try await board.comment(id, logged) }
        if d.resume.ci != true && conv(s) && !(s.ledger ?? []).isEmpty && openOf(s).isEmpty {
            if d.resume.extraRound == true { s.sendBacks = max(0, maxSendBacks - 1) }
            s.decidedAt = now; s.overrideSeen = now
            return try await confirmReview(&card, &s, "The decider dropped the remaining findings.")
        }
        guard d.resume.ci == true else { return try await deliver(&card, &s, text, d.resume, who: who) }
        let a = DispatcherCore.ciAction(text)
        s.ciAction = a.kind
        switch a.kind {
        case "discard":
            try await moveTo(&card, .discarded)
            for t in [s.builder, s.verifier].compactMap({ $0 }) { _ = try await act("settle \(t)") { try await t3.settle(t) } }
            enter(&s, .stopped)
        case "rescope":
            // The open question keeps the groomer from starting the same card unchanged; its decision narrows the scope.
            let narrow = a.text.jsReplaceAll(#"\s+"#, with: " ").replacingOccurrences(of: "]", with: ")").jsSlice(400)
            let q = "- [NEEDS CLARIFICATION: CI stayed red on \(s.pr ?? ""); narrow the card: \(narrow) — default: build only what that sentence keeps, nothing else — owner: decider]"
            let desc = "\(card.desc)\n\(q)"
            _ = try await act("rescope \(id)") { try await board.setDesc(id, desc) }
            card.desc = desc
            try await moveTo(&card, .toDo)
            try await say(card, "Back to To Do for a narrower card (decider): \(a.text.jsSlice(600)). PR \(s.pr ?? "") stays open for the planner to reuse or close.")
            for t in [s.builder, s.verifier].compactMap({ $0 }) { _ = try await act("settle \(t)") { try await t3.settle(t) } }
            s.phase = .forgotten
        case "rerun":
            let url = s.pr ?? ""
            _ = try await act("rerun failed checks \(url)") { try await gh.rerunFailed(url) }
            s.decidedAt = now; enter(&s, .ci)
            try await moveTo(&card, .verifying)
        default:
            s.ciFixes = max(0, maxCiFixes - 1) // one last fix round
            try await deliver(&card, &s, a.text, d.resume, who: who)
        }
    }

    /// The owner redirects the builder with a card comment "override: ..." while it builds, waits on CI or is being verified.
    /// A running verifier is abandoned. True when an override was sent.
    func override(_ card: inout BoardCard, _ s: inout DispatcherCardRecord) async throws -> Bool {
        guard [.building, .ci, .verifying].contains(s.phase), let builder = s.builder else { return false }
        let ov = DispatcherCore.humanComments(try await board.comments(card.id), since: s.overrideSeen ?? s.startedAt)
            .filter { JSRegex(#"^\s*override:"#, "i").test($0.text) }
        guard let last = ov.last else { return false }
        s.overrideSeen = last.date
        if conv(s) { s.lastVerdict = "override" } // the builder may rightly push nothing after an override: it is reviewed, not nudged
        if s.phase == .verifying, let v = s.verifier { _ = try await act("abandon verifier \(v)") { try await t3.settle(v) } }
        let text = try prompt("answer", ["answer": last.text.jsReplace(#"^\s*override:\s*"#, with: "", flags: "i"),
                                         "who": "\(owner) (override; this replaces any earlier instruction that conflicts)"], business: s.business)
        _ = try await act("send override \(s.shortLink)") { try await t3.send(builder, text) }
        enter(&s, .building); try await moveTo(&card, .building)
        try await say(card, "\(owner)'s override sent to the builder; back to Building.")
        return true
    }

    /// The PR's head moved: verify again, at most `maxReverifies` times, then the owner.
    func reverify(_ card: inout BoardCard, _ s: inout DispatcherCardRecord, _ why: String) async throws {
        let n = (s.reverifies ?? 0) + 1, max = repoSettings(of: s).maxReverifies ?? config.maxReverifies ?? 3
        s.reverifies = n
        if n > max {
            return try await needOwner(&card, &s, "\(why), for the \(n)th time. Something keeps pushing to the PR. Reply anything to re-verify.", DispatcherResume(to: .ci))
        }
        try await say(card, "\(why); re-verifying (\(n)/\(max)).")
        try await moveTo(&card, .verifying)
        enter(&s, .ci)
    }
}
