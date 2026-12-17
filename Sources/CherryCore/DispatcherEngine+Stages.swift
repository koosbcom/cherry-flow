import Foundation

// CF-380: stage and promote cards, port of steps 8, 12c, 13, 13b and 13c of the Node dispatcher's lib/engine.mjs. A stage card
// (`Stage: local|dev|prod`) runs the stage prompt and waits for the owner's approval with the commits it pinned; prod deploys
// only the pins approved before it and asks the owner to choose when it would ship others. A promote card (`Promote: feature/…`)
// opens the PR from the feature branch into the base; a conflict gets a card that merges the base into the feature branch, and
// the merge itself is the owner's. Also here: the T3 self-test that stops new threads on a T3 version nobody tested.
// Names follow the Node ones.

/// What prod would ship that the owner did not approve.
public struct DispatcherPinsAsk: Codable, Equatable, Sendable {
    public var approved: Array<String>
    public var would: Array<String>
    /// The agent stopped before deploying.
    public var blocked: Bool
    public var at: Date
}

/// The owner chose to ship other commits than the approved pins, with a reason.
public struct DispatcherShipAnyway: Codable, Equatable, Sendable {
    public var reason: String
    public var pins: Array<String>
    public var at: Date
}

extension DispatcherPhase {
    /// Where an owner's answer goes on a stage card: approve or reject the stage.
    public static let stage = Self("stage")
    /// The owner merges a PR only they may merge, or rejects it.
    public static let merge = Self("merge")
    /// Prod would ship other commits: test again from local, or ship anyway.
    public static let pins = Self("pins")
}

extension DispatcherEngine {
    // MARK: T3 self-test

    /// Asks T3 for its version once a tick. An untested version stops every new thread (builders, verifiers, deciders,
    /// groomers) and tells the owner once, not on every tick; running threads go on being read.
    mutating func selfTest() async {
        guard case .unsupported(let version) = await t3.selfTest() else {
            startsStopped = nil
            if state.t3Unsupported != nil { state.t3Unsupported = nil; save() }
            return
        }
        startsStopped = version
        if state.t3Unsupported == version { return }
        state.t3Unsupported = version; save()
        let text = "T3 \(version) is a version the dispatcher was not tested with, so it starts no new threads. Update Cherry Flow or T3; running cards go on."
        emit(DispatcherEvent(t: now, warn: text))
        notify(mask(text))
    }

    // MARK: Pins

    /// The pins the owner approved on the stage cards this card depends on, the later dependency winning, one per repo. After a
    /// local stage, prod depends on promote cards: the merge commit of each promote PR holds exactly what was approved locally,
    /// so it counts as approved. A promote PR that is not merged gives no pins at all (prod then blocks rather than deploy part
    /// of the feature); nil when GitHub could not be read.
    func approvedPins(_ desc: String) async -> Array<String>? {
        var repos: Array<String> = [], byRepo: [String: String] = [:]
        func add(_ pin: String) {
            let repo = pin.components(separatedBy: "@")[0].lowercased()
            if byRepo[repo] == nil { repos.append(repo) }
            byRepo[repo] = pin
        }
        var missing = false
        for d in DispatcherCore.depsOf(desc) {
            for (k, v) in state.cards.sorted(by: { $0.key < $1.key }) where k == d || v.shortLink == d {
                (v.approvedPins ?? []).forEach(add)
                guard v.promote != nil, let url = v.pr, v.phase == .done else { continue }
                let pr: PRInfo
                do { pr = try await gh.pr(url) } catch {
                    note(v.shortLink, "merge commit not read: \(Self.message(error))"); return nil
                }
                if pr.state == "MERGED", let oid = pr.mergeCommit { add("\(v.repo)@\(oid)") } else { missing = true }
            }
        }
        return missing ? [] : repos.map { byRepo[$0]! }
    }

    // MARK: Stage cards

    /// A stage card's reply. True when it was dealt with here: STAGE READY goes to the owner (or, on prod pinning other commits,
    /// to the pins choice), a prod agent that would ship other commits goes to the pins choice, and a stage never opens a PR.
    func stageReply(_ card: inout BoardCard, _ s: inout DispatcherCardRecord, _ reply: String) async throws -> Bool {
        guard let stage = s.stage else { return false }
        if DispatcherCore.stageReady(reply) {
            let note = DispatcherCore.cardNote(reply) ?? ""
            // A prod note pinning other commits than it was given never reaches the approval as if nothing happened.
            if stage == "prod", let given = s.givenPins, !given.isEmpty, !DispatcherCore.samePins(DispatcherCore.pinnedIn(note), given) {
                try await pinsDiffer(&card, &s, DispatcherCore.pinnedIn(note), blocked: false); return true
            }
            try await moveTo(&card, .needsYou)
            let topic = DispatcherCore.topicOf(card.desc), what = topic.isEmpty ? "this feature" : topic
            try await say(card, stage == "prod"
                ? "\(owner) ask: Approve the prod stage of \(what)? Test and approve it in Cherry Flow ▸ Deliverables: the note above has the link, steps, pins and evidence, and the approval there records which commits you approved. A bare `approve` on this card is not taken for prod; `reject: <what is wrong>` is."
                : "\(owner) ask: Approve the \(stage) stage of \(what)? Test and approve it in Cherry Flow ▸ Deliverables: the note above has the link, steps, pins and evidence.\nOr reply `approve` or `reject: <what is wrong>` here.")
            s.resume = DispatcherResume(to: .stage); s.askAt = now; enter(&s, .asking)
            return true
        }
        let r = DispatcherCore.parseResult(reply)
        if stage == "prod", case .blocked(_, let text) = r, !DispatcherCore.wouldShip(reply).isEmpty || JSRegex(#"pins?\b[^\n]*\bdiffer"#, "i").test(text) {
            try await pinsDiffer(&card, &s, DispatcherCore.wouldShip(reply), blocked: true); return true
        }
        if case .pr(let url) = r {
            try await needOwner(&card, &s, "A stage card opens no PR, but the stage agent reported \(url). Reply anything to run the stage again.")
            return true
        }
        return false
    }

    /// Prod would ship (or pinned) other commits than the ones it was given. Never a decider's call: the owner chooses in Cherry
    /// Flow between testing again from local and shipping anyway with a reason.
    func pinsDiffer(_ card: inout BoardCard, _ s: inout DispatcherCardRecord, _ would: Array<String>, blocked: Bool) async throws {
        let approved = s.givenPins ?? []
        s.pinsAsk = DispatcherPinsAsk(approved: approved, would: would, blocked: blocked, at: now)
        try await moveTo(&card, .needsYou)
        let a = approved.isEmpty ? "Approved: none" : approved.map { "Approved: \($0)" }.joined(separator: "\n")
        let w = would.isEmpty ? "Would ship: not reported" : would.map { "Would ship: \($0)" }.joined(separator: "\n")
        let state = blocked ? "Nothing was deployed." : "The stage note pins these commits; check what is running before you choose."
        try await say(card, "\(owner) ask: Prod would ship code you didn't approve.\n\(a)\n\(w)\n\(state)\nChoose in Cherry Flow ▸ Deliverables: test it again from local, or ship it anyway with a reason.")
        s.resume = DispatcherResume(to: .pins); s.askAt = now; enter(&s, .asking)
    }

    /// The owner's answer to a stage, merge or pins ask. False for any other ask.
    func stageAsk(_ card: inout BoardCard, _ s: inout DispatcherCardRecord, _ answer: String, _ r: DispatcherResume) async throws -> Bool {
        switch r.to {
        case .stage:
            guard let a = DispatcherCore.stageAnswer(answer) else {
                try await say(card, s.stage == "prod" ? "Test and approve this stage in Cherry Flow ▸ Deliverables, or reply `reject: <what is wrong>`." : "Reply `approve` or `reject: <what is wrong>` to this stage.")
                return true
            }
            switch a {
            case .reject(let why): try await toBacklog(&card, &s, "Stage rejected by \(owner): \(why)")
            case .approve(let pins), .ship(_, let pins):
                // Prod is approved only with the commits it ran, which Cherry Flow adds from the stage note.
                if s.stage == "prod" && pins.isEmpty {
                    try await say(card, "Approve this in Cherry Flow ▸ Deliverables, where the test steps are: the approval there records which commits you approved. A bare `approve` is not taken for prod.")
                    return true
                }
                s.approvedPins = pins
                try await finish(&card, &s, "Stage approved by \(owner)\(pins.isEmpty ? "" : " at \(pins.joined(separator: ", "))").")
            }
            return true
        case .merge:
            guard let rej = JSRegex(#"^\s*reject\s*:\s*([\s\S]+)$"#, "i").first(answer)?[1] else {
                try await say(card, "Merge \(s.wait?.pr ?? "the PR") on GitHub and I continue by myself, or reply `reject: <why>`.")
                return true
            }
            let why = rej.jsTrimmed
            let mergeable = try await s.wait.asyncMap { try await gh.reviews($0.pr).mergeable }
            if s.promote != nil, mergeable == "CONFLICTING" || JSRegex("conflict", "i").test(rej) {
                try await mergeBase(&card, &s, "\(s.wait?.pr ?? s.pr ?? "") conflicts with \(repoSettings(of: s).baseBranch ?? "the base"). \(owner): \(why)")
                return true
            }
            s.wait = nil
            try await toBacklog(&card, &s, "Merge rejected by \(owner): \(why.jsSlice(1000))\nMove the card back to Ready when it should be tried again.")
            return true
        case .pins:
            guard let a = DispatcherCore.pinsAnswer(answer) else {
                try await say(card, "Choose in Cherry Flow ▸ Deliverables: test it again from local, or ship it anyway with a reason.")
                return true
            }
            switch a {
            case .reject(let why):
                s.pinsAsk = nil
                try await toBacklog(&card, &s, "\(owner) chose to test it again from local: \(why)")
            case .approve:
                try await say(card, "Choose in Cherry Flow ▸ Deliverables: test it again from local, or ship it anyway with a reason.")
            case .ship(let reason, let pins):
                if pins.isEmpty || reason.isEmpty {
                    try await say(card, "Ship anyway needs a reason and the commits to ship. Choose it in Cherry Flow ▸ Deliverables.")
                    return true
                }
                s.givenPins = pins; s.shipAnyway = DispatcherShipAnyway(reason: reason, pins: pins, at: now); s.pinsAsk = nil
                try await deliver(&card, &s, "\(owner) approved shipping these commits instead of the approved pins. Deploy exactly these, nothing else:\n\(pins.joined(separator: "\n"))\n\(owner)'s reason: \(reason)\nThen finish the stage: the CARD NOTE pins these commits, and the last line is RESULT: STAGE READY.", DispatcherResume(to: .building), who: owner)
                try await say(card, "\(owner) chose to ship anyway: \(reason)\nShip pins: \(pins.joined(separator: ", ")). Resuming the stage.")
            }
            return true
        default:
            return false
        }
    }

    // MARK: Promote cards and merges only the owner does

    /// Waiting for a merge of the card's own PR, or of a promote PR into the base, waits for the owner: it is their ask.
    func ownMerge(_ s: DispatcherCardRecord, _ w: DispatcherWait) -> Bool {
        w.needs == "merged" && (s.promote != nil || (s.pr != nil && w.pr == s.pr))
    }

    func askMerge(_ card: inout BoardCard, _ s: inout DispatcherCardRecord) async throws {
        s.wait?.own = true; s.wait?.checkedAt = .distantPast; s.askAt = now; s.resume = DispatcherResume(to: .merge)
        enter(&s, .asking); try await moveTo(&card, .needsYou)
        let base = repoSettings(of: s).baseBranch ?? "the base"
        try await say(card, "\(owner) ask: Merge \(s.wait?.pr ?? "") yourself on GitHub: nothing else merges a pull request into \(base) here. I check every \(waitCheckMinutes) min and continue by myself once it is merged.\nIf it should not be merged, reply `reject: <why>`. When it has conflicts, I make a card that merges \(base) into the feature branch, and ask you again once the PR is mergeable.")
    }

    /// While the merge ask waits, the PR is looked at every `waitCheckMinutes`: merged ends the card (or resumes the builder),
    /// a promote PR that conflicts goes back to a merge card. True when it moved the card.
    func checkMerge(_ card: inout BoardCard, _ s: inout DispatcherCardRecord) async throws -> Bool {
        guard let w = s.wait, minutes(since: w.checkedAt) >= Double(waitCheckMinutes) else { return false }
        s.wait?.checkedAt = now
        let pr = try await gh.reviews(w.pr)
        if pr.state == "MERGED" {
            s.wait = nil
            if s.promote != nil { s.pr = s.pr ?? w.pr; try await finish(&card, &s, "\(w.pr) merged by \(owner)."); return true }
            let builder = s.builder ?? "", text = try prompt("answer", ["answer": "The dependency is met: \(w.pr) is merged. Continue the card from where you stopped.", "who": "the dispatcher"], business: s.business)
            _ = try await act("send answer \(s.shortLink)") { try await t3.send(builder, text) }
            s.blocked = 0; enter(&s, .building); try await moveTo(&card, .building)
            try await say(card, "\(w.pr) merged by \(owner); builder resumed.")
            return true
        }
        if pr.mergeable == "CONFLICTING" && s.promote != nil {
            try await mergeBase(&card, &s, "\(w.pr) conflicts with \(repoSettings(of: s).baseBranch ?? "the base")")
            return true
        }
        return false
    }

    /// The promote PR conflicts with the base. One card merges the base into the feature branch; the promote card waits until
    /// its PR is mergeable, then carries on. A second card is made only once the first is done.
    func mergeBase(_ card: inout BoardCard, _ s: inout DispatcherCardRecord, _ text: String) async throws {
        guard let url = JSRegex(#"https://github\.com/[\w.-]+/[\w.-]+/pull/\d+"#).first(text)?[0] ?? s.pr else {
            return try await blocked(&card, &s, "decision", text)
        }
        s.pr = s.pr ?? url
        let base = repoSettings(of: s).baseBranch ?? "main", promote = s.promote ?? ""
        let topicLine = DispatcherCore.topicOf(card.desc), topic = topicLine.isEmpty ? promote : topicLine
        let last = s.mergeCard.flatMap { m in state.cards.values.first { $0.shortLink == m } }
        if s.mergeCard == nil || last?.phase == .done {
            let prefix = JSRegex(#"^\[[^\]]+\]"#).first(card.title)?[0] ?? "[\(s.business ?? "Project")]"
            let title = "\(prefix) \(topic): merge \(base) into the feature branch"
            let desc = "Topic: \(topic)\nType: build\nRepo: \(s.repo)\nBase: \(promote)\nDepends on: none\n\n## Goal\nThe promote PR \(url) conflicts with `\(base)`. Merge `origin/\(base)` into `\(promote)` and resolve every conflict so both sides keep working: what is on `\(base)` as it is there, and this feature as it is on the branch. Change nothing else.\n\n## Acceptance criteria\n- [ ] AC1 One PR into `\(promote)` holding a merge of `origin/\(base)` with every conflict resolved, and no other change.\n- [ ] AC2 The repo's build and tests pass on the merged branch.\n- [ ] AC3 After it merges, \(url) shows as mergeable."
            let made = try await act("create merge card for \(s.shortLink)") { try await board.createCard(title: title, desc: desc, list: .toDo) }
            s.mergeCard = (made ?? nil)?.id ?? "created"
        }
        let mc = s.mergeCard ?? "created"
        s.wait = DispatcherWait(pr: url, needs: "mergeable", since: now, checkedAt: now, text: "conflicts with \(base); \(mc) merges \(base) into \(promote)")
        enter(&s, .waiting); try await moveTo(&card, .ready)
        try await say(card, "\(url) conflicts with \(base). Created \(mc) to merge \(base) into \(promote). I check every \(waitCheckMinutes) min and continue once the PR is mergeable.")
    }
}
