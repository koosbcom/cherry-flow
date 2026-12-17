import Foundation

// CF-380: review loops that converge, port of the step 7 part of the Node dispatcher's lib/engine.mjs. Only repos with
// `converge` use it; the others keep the plain send-back loop of DispatcherEngine+Verify.swift. Findings get stable ids (F1, F2,
// ...) in a ledger on the card's record; later reviews check those and the lines changed since, the builder fixes or disputes
// each one, the decider rules on disputes and drift, and the owner can drop findings. Names follow the Node ones.

/// One finding of a review ledger.
public struct DispatcherFinding: Codable, Equatable, Sendable {
    public var id: String
    public var text: String
    public var file: String?
    /// open, disputed, fixed, withdrawn or dropped.
    public var status: String
    /// The review that raised it.
    public var round: Int
    /// The reviewer's latest evidence while it stays open.
    public var note: String?
    public var noteRound: Int?
    /// What the builder said: fixed, or "dispute: <why>".
    public var claim: String?
    /// The decider's or the owner's ruling.
    public var ruling: String?
    public init(id: String, text: String, file: String?, status: String, round: Int) {
        self.id = id; self.text = text; self.file = file; self.status = status; self.round = round
    }
    /// Open or disputed: still blocks the PR.
    public var live: Bool { status == "open" || status == "disputed" }
}

extension DispatcherEngine {
    func conv(_ s: DispatcherCardRecord) -> Bool { repoSettings(of: s).converge }
    func openOf(_ s: DispatcherCardRecord) -> Array<DispatcherFinding> { (s.ledger ?? []).filter(\.live) }

    func nextId(_ s: DispatcherCardRecord) -> String {
        "F\((s.ledger ?? []).reduce(0) { max($0, Int($1.id.dropFirst()) ?? 0) } + 1)"
    }

    func addFindings(_ s: inout DispatcherCardRecord, _ list: Array<DispatcherCore.Finding>, _ round: Int) {
        if s.ledger == nil { s.ledger = [] }
        for f in list { s.ledger!.append(DispatcherFinding(id: nextId(s), text: f.text.jsSlice(1500), file: f.file, status: "open", round: round)) }
    }

    /// A finding that stayed open carries the reviewer's latest evidence, so the builder works from what failed this time.
    func findingsText(_ fs: Array<DispatcherFinding>) -> String {
        fs.map { f in
            let still = f.note.flatMap { n in f.status == "open" ? "\n   Still open after review \(f.noteRound.map(String.init) ?? ""): \(n)" : nil } ?? ""
            return "\(f.id). \(f.text)\(still)"
        }.joined(separator: "\n")
    }

    func ledgerForReviewer(_ s: DispatcherCardRecord) -> String {
        let lines = (s.ledger ?? []).filter { $0.status != "withdrawn" }.map { f in
            "\(f.id) [\(f.status)\(f.claim.map { "; builder says \($0)" } ?? "")\(f.ruling.map { "; \($0)" } ?? "")]: \(f.text)"
        }
        return lines.isEmpty ? "none" : lines.joined(separator: "\n")
    }

    func ledgerLine(_ s: DispatcherCardRecord, _ round: Int, _ drift: Bool = false) -> String {
        DispatcherCore.ledgerLine((s.ledger ?? []).map { DispatcherCore.LedgerEntry(id: $0.id, status: $0.status, round: $0.round) }, round: round, drift: drift)
    }

    /// Added to the verifier's first prompt on a converge repo.
    var onePass: String {
        "\n\nList every blocking finding in this review. Later reviews of this PR only check the findings you list now and the lines changed to fix them, so anything you leave out now will not block the PR later. A gap that can be fixed only by changing a locked test (a deadline, assertion or case in a locked test file) is never a FAIL: list it under Follow-ups as `locked test: <file> <gap>`, so \(owner) can approve the unlock on its own card.\n"
    }

    func keepFollowups(_ s: inout DispatcherCardRecord, _ text: String) {
        let t = text.jsTrimmed
        if !t.isEmpty { s.followups = (s.followups ?? []) + [t.jsSlice(1500)] }
    }

    func postFollowups(_ card: BoardCard, _ s: inout DispatcherCardRecord) async throws {
        let dropped = (s.ledger ?? []).filter { $0.status == "dropped" }
            .map { "- \($0.id) (dropped): \($0.text.components(separatedBy: "\n")[0].jsSlice(300))" }
        let all = dropped + (s.followups ?? [])
        if !all.isEmpty { try await say(card, "Follow-ups (not blocking), to turn into new tasks:\n\(all.joined(separator: "\n").jsSlice(3000))") }
        s.followups = []
    }

    /// The verifier's prompt and whether this run is a confirm review: the plain prompt, the first converge prompt (one pass), or
    /// the recheck of the ledger.
    func verifierPrompt(_ s: DispatcherCardRecord, _ rc: CardRepo, _ vars: [String: String]) throws -> (String, Bool) {
        let plain = try prompt("verifier", vars, business: s.business)
        guard rc.converge else { return (plain, false) }
        guard !(s.ledger ?? []).isEmpty else { return (plain + onePass, false) }
        let prev = s.verifiedHead, head = s.head ?? "", confirm = s.confirm == true || prev == head
        var v = vars
        v["prev_head"] = prev ?? "unknown"; v["ledger"] = ledgerForReviewer(s); v["replies"] = s.replies ?? "none"
        v["owner_answer"] = s.ownerAnswer ?? "none"
        v["scope"] = confirm
            ? "The head did not change since the last review (\(short(prev))): no new findings are allowed. FAIL only if an earlier finding above is still OPEN; put anything else under Follow-ups."
            : "New findings are allowed only for defects in lines changed between \(prev ?? "") and \(head) (`git diff \(prev ?? "")..\(head)`). Anything you notice elsewhere goes under Follow-ups, even if it is real."
        return (try prompt("verifierRecheck", v, business: s.business), confirm)
    }

    /// A FAIL on a converge repo. `full` is the verifier's whole reply: the recheck prompt asks for the F<n> status lines before
    /// the VERDICT line.
    func convergeFail(_ card: inout BoardCard, _ s: inout DispatcherCardRecord, _ findings: String, _ full: String) async throws {
        s.reviews = (s.reviews ?? 0) + 1; s.lastVerdict = "fail"
        let round = s.reviews!, first = (s.ledger ?? []).isEmpty
        var drift = false
        let r = DispatcherCore.parseRecheck(findings)
        if first {
            s.sendBacks = 0; s.extraRoundUsed = false // a card that was mid-loop before converge was turned on starts over once
            let whole = JSRegex(#"^[\s#*_]*follow[ -]?ups?\b"#, "im").split(findings)[0].jsTrimmed
            addFindings(&s, r.fresh.isEmpty ? [DispatcherCore.Finding(text: whole.isEmpty ? "(no findings given)" : whole, file: nil)] : r.fresh, round)
            keepFollowups(&s, r.followups)
        } else {
            let marks = DispatcherCore.parseRecheck(full).marks.merging(r.marks) { $1 }
            for i in s.ledger!.indices {
                guard let m = marks[s.ledger![i].id], s.ledger![i].live else { continue }
                s.ledger![i].status = m.status
                if !m.why.isEmpty { s.ledger![i].note = m.why.jsSlice(600); s.ledger![i].noteRound = round }
            }
            addFindings(&s, r.fresh, round)
            keepFollowups(&s, r.followups)
            drift = !s.ledger!.contains { $0.live && $0.round < round }
        }
        let confirmed = s.confirmRun == true
        s.confirmRun = false
        let line = ledgerLine(s, round, drift), open = openOf(s), rc = repoSettings(of: s)
        if drift {
            let ids = open.map(\.id).joined(separator: " ")
            // A confirm review may not raise new findings, so the decider has nothing left to weigh: the owner decides.
            if (s.drifts ?? 0) >= 1 || rc.decider == nil || confirmed {
                return try await needOwner(&card, &s, "\(line) Every earlier finding is fixed, withdrawn or dropped, and the reviewer raised new ones on code it had already seen. Reply \"drop \(ids)\" to make them follow-ups (dropping every open one accepts this head), or say what the builder must fix.\n\(findingsText(open).jsSlice(1500))", DispatcherResume(to: .building, review: true))
            }
            s.drifts = (s.drifts ?? 0) + 1
            return try await decide(&card, &s, "\(line) Every earlier finding is fixed, withdrawn or dropped; the reviewer raised new ones. Rule on each new finding: keep it only if it breaks an acceptance criterion or the correctness of code this PR changed.", DispatcherResume(to: .building, review: true), kind: "drift", findings: ledgerForReviewer(s))
        }
        if s.sendBacks >= maxSendBacks {
            let ask = "\(line) Verifier failed it \(s.sendBacks + 1) times. Decide what the builder should do in one last round, or escalate.\nOpen findings:\n\(findingsText(open).jsSlice(1500))"
            if s.extraRoundUsed != true {
                s.extraRoundUsed = true
                return try await decide(&card, &s, ask, DispatcherResume(to: .building, extraRound: true, review: true), kind: "stuck", findings: ledgerForReviewer(s).jsSlice(4000))
            }
            return try await needOwner(&card, &s, "\(line) Verifier failed it \(s.sendBacks + 1) times, after a decider round. Open findings:\n\(findingsText(open).jsSlice(1500))\nReply with what to do; \"drop F<n> ...\" makes findings follow-ups.", DispatcherResume(to: .building, review: true))
        }
        let builder = s.builder ?? "", text = try prompt("findingsLedger", ["findings": findingsText(open), "pr_url": s.pr ?? "", "line": line], business: s.business)
        _ = try await act("send findings \(s.shortLink)") { try await t3.send(builder, text) }
        s.sendBacks += 1
        enter(&s, .building); try await moveTo(&card, .building)
        try await say(card, "Verifier: FAIL (send-back \(s.sendBacks)/\(maxSendBacks)). \(line)\nFindings sent to builder:\n\(findingsText(open).jsSlice(1200))")
    }

    /// A PASS on a converge repo: every live finding counts as fixed, and the follow-ups go on the card.
    func convergePass(_ card: inout BoardCard, _ s: inout DispatcherCardRecord, _ findings: String) async throws {
        s.lastVerdict = "pass"; s.reviews = (s.reviews ?? 0) + 1
        for i in (s.ledger ?? []).indices where s.ledger![i].live { s.ledger![i].status = "fixed" }
        keepFollowups(&s, DispatcherCore.parseRecheck(findings).followups)
        try await postFollowups(card, &s)
    }

    /// The builder came back with a PR. True when the dispatcher dealt with it here (the same head after a FAIL).
    mutating func convergeReturn(_ card: inout BoardCard, _ s: inout DispatcherCardRecord, _ reply: String) async throws -> Bool {
        let reps = DispatcherCore.parseReplies(reply)
        for i in (s.ledger ?? []).indices {
            guard let r = reps[s.ledger![i].id], s.ledger![i].live else { continue }
            if r.kind == "dispute" { s.ledger![i].status = "disputed"; s.ledger![i].claim = "dispute: \(r.why)".jsSlice(400) }
            else { s.ledger![i].claim = "fixed" }
        }
        let ids = reps.keys.sorted { (Int($0.dropFirst()) ?? 0, $0) < (Int($1.dropFirst()) ?? 0, $1) }
        let replies = ids.map { id in "\(id): \(reps[id]!.kind)\(reps[id]!.why.isEmpty ? "" : " (\(reps[id]!.why))")" }.joined(separator: "\n").jsSlice(2000)
        s.replies = replies.isEmpty ? "none" : replies
        guard s.lastVerdict == "fail", s.confirm != true, let verified = s.verifiedHead else { return false }
        let pr = try await gh.pr(s.pr ?? "")
        if pr.headSha != verified { s.pushNudged = false; return false }
        let disputed = (s.ledger ?? []).filter { $0.status == "disputed" }
        if !disputed.isEmpty {
            s.pushNudged = false
            let list = disputed.map { f in
                "\(f.id). \(f.text.components(separatedBy: "\n")[0].jsSlice(300))\n   Builder: \((f.claim ?? "").jsReplace(#"^dispute:\s*"#, with: "").jsSlice(300))"
            }.joined(separator: "\n")
            let names = disputed.map(\.id)
            try await decide(&card, &s, "\(ledgerLine(s, s.reviews ?? 1)) The builder disputes \(names.joined(separator: ", ")) and pushed nothing (head \(short(verified))). Rule on each disputed finding.\nDisputed findings:\n\(list.jsSlice(2400))\nReply \"drop \(names.joined(separator: " "))\" to make them follow-ups, or say what the builder must fix.", DispatcherResume(to: .building, review: true), kind: "dispute", findings: ledgerForReviewer(s))
            return true
        }
        if s.pushNudged != true {
            s.pushNudged = true; s.phaseAt = now
            let builder = s.builder ?? "", text = try prompt("nudgePush", ["head": short(verified), "findings": findingsText(openOf(s))], business: s.business)
            _ = try await act("nudge builder \(s.shortLink) to push") { try await t3.send(builder, text) }
            return true
        }
        s.pushNudged = false
        try await blocked(&card, &s, "no-push", "returned \(short(verified)) again without a push or a dispute")
        return true
    }

    /// The decider's DROP / KEEP lines. Returns a short note for the card.
    func applyRulings(_ s: inout DispatcherCardRecord, _ text: String) -> String {
        let r = DispatcherCore.parseRulings(text)
        var notes: Array<String> = []
        for d in r.drop {
            guard let i = s.ledger?.firstIndex(where: { $0.id == d.id }), s.ledger![i].live else { continue }
            s.ledger![i].status = "dropped"
            s.ledger![i].ruling = "dropped by the decider\(d.why.isEmpty ? "" : ": \(d.why)")".jsSlice(300)
            notes.append("\(d.id) dropped\(d.why.isEmpty ? "" : " (\(d.why))")")
        }
        for id in r.keep {
            guard let i = s.ledger?.firstIndex(where: { $0.id == id }), s.ledger![i].status == "disputed" else { continue }
            s.ledger![i].status = "open"; s.ledger![i].ruling = "kept by the decider"
        }
        return notes.isEmpty ? "" : notes.joined(separator: "; ") + "\n"
    }

    /// Nothing open after a ruling: the same head gets a confirm review, where no new finding may block.
    func confirmReview(_ card: inout BoardCard, _ s: inout DispatcherCardRecord, _ why: String) async throws {
        s.confirm = true; enter(&s, .ci); try await moveTo(&card, .verifying)
        try await say(card, "\(why) Nothing is open, so \(short(s.verifiedHead)) gets a confirm review.")
    }

    /// The owner's answer to a ledger ask: "drop F<n>" drops findings; with nothing open the reviewed head passes (or, if it
    /// moved, gets a confirm review); otherwise the answer goes to the builder and the counters start over.
    func reviewAnswer(_ card: inout BoardCard, _ s: inout DispatcherCardRecord, _ answer: String) async throws {
        let ids = DispatcherCore.dropIds(answer)
        var dropped: Array<String> = []
        for i in (s.ledger ?? []).indices where ids.contains(s.ledger![i].id) && s.ledger![i].live {
            s.ledger![i].status = "dropped"; s.ledger![i].ruling = "dropped by \(owner)"; dropped.append(s.ledger![i].id)
        }
        s.sendBacks = 0; s.extraRoundUsed = false; s.drifts = 0; s.ownerAnswer = answer.jsSlice(1500)
        if openOf(s).isEmpty {
            let pr = try await gh.pr(s.pr ?? "")
            if pr.headSha == s.verifiedHead {
                try await say(card, "\(owner) dropped \(dropped.isEmpty ? "the open findings" : dropped.joined(separator: ", ")); nothing is open, so \(short(s.verifiedHead)) counts as passed.")
                try await postFollowups(card, &s)
                return try await passed(&card, &s)
            }
            return try await confirmReview(&card, &s, "\(owner) dropped \(dropped.joined(separator: ", ")).")
        }
        try await deliver(&card, &s, answer, DispatcherResume(to: .building), who: owner)
        try await say(card, "Got \(owner)'s answer; resuming building with \(openOf(s).map(\.id).joined(separator: ", ")) open.")
    }
}
