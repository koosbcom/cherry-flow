import CherryCore
import Foundation

// CF-287: an "approve to ship" ask shows only once its PR was read with gh for that very ask. A PR that conflicts with
// main goes back to the builder by itself; any other can go back by hand, with a note. Each send-back is followed until
// the dispatcher shows it took effect. See Sources/CherryCore/SendBack.swift for the rules.

struct SendBackState {
    /// Card id to the ask its PR was read for, and what that read said.
    var checks: [String: ApprovalCheck] = [:]
    var reads: [String: ApprovalRead] = [:]
    /// Cards whose send-back is on its way.
    var sending: Set<String> = []
    /// Card id to the ask already sent back, so that decision stays hidden.
    var handled: [String: TrelloComment] = [:]
    /// Send-backs the builder got, followed until a new head lands or the builder stops without one.
    var followed: [String: SentBack] = [:]
    /// Send-backs made after the head moved, waiting for the approval of the new head.
    var held: [String: HeldSendBack] = [:]
    var notes: [String: String] = [:]
    /// What was last written for CherryAgent.
    var shared: [String: SharedApprovalCheck] = [:]
}

struct ApprovalRead {
    var at: Date
    var reading = false
    /// Conflicts this app could not send back. After two, the decision shows the problem instead.
    var failures = 0
}

/// GitHub may still be working out whether a PR merges; a failed check is tried again after this too.
private let approvalReread: TimeInterval = 20
/// A ready PR is read again after this, in case main moved on and it conflicts now.
private let approvalRecheck: TimeInterval = 300

extension AppModel {
    /// The checks the decision filter uses. A card whose send-back is under way has none, so its approval stays hidden.
    func approvalChecks() -> [String: ApprovalCheck] {
        sendBack15.checks.filter { id, c in sendBack15.handled[id] != c.ask && sendBack15.held[id] == nil && sendBack15.followed[id] == nil }
    }

    /// The decisions as the Mac shows and announces them: approvals only with a valid check for that ask and head.
    func gatedApprovals(_ decisions: [Decision]) -> [Decision] {
        gatesApprovals ? gatedDecisions(decisions, checks: approvalChecks(), states: files.value?.cards ?? [:]) : decisions
    }

    /// The send-back waiting for this card's next approval, if any.
    func heldSendBack(_ card: String) -> HeldSendBack? { sendBack15.held[card] }

    /// Drops a held send-back; its note goes back into the box.
    func cancelHeld(_ card: String) {
        guard let h = sendBack15.held.removeValue(forKey: card) else { return }
        sendBack15.handled[card] = nil
        if case .manual(let note) = h.reason, !note.isEmpty { sendBack15.notes[card] = note }
    }

    /// Whether this app reads PRs before showing approvals. The sample board and Trello show them as they are.
    var gatesApprovals: Bool { onCherry && !sample }

    /// Cards whose approval must not be announced: sent back, or about to be.
    var approvalsHeldBack: Set<String> {
        var ids = Set(sendBack15.followed.keys).union(sendBack15.held.keys)
        for (id, c) in sendBack15.checks { if case .sendBack = c.gate { ids.insert(id) } }
        return ids
    }

    /// The decision screen offers the send-back where it works: an approval on Cherry Flow, or the sample board.
    func canSendBack(_ d: Decision) -> Bool { d.canSendBack && (sample || (onCherry && d.card?.pr != nil)) }

    /// "Check again" on an approval whose PR could not be checked.
    func recheckApproval(_ card: String) { sendBack15.reads[card]?.at = .distantPast; followApprovals() }

    /// Runs after each look at the board.
    func followApprovals() {
        guard gatesApprovals, let data = files.value else { return }
        let now = Date()
        followSentBacks(data, now)
        followHeld(data)
        defer { shareChecks() }
        for d in snapshot.decisions where d.kind == .merge {
            guard let card = d.card, let ask = d.ask, let pr = card.pr else { continue }
            let id = card.id
            if sendBack15.handled[id] == ask || sendBack15.held[id] != nil || sendBack15.followed[id] != nil { continue }
            let same = sendBack15.checks[id]?.ask == ask
            if same, let r = sendBack15.reads[id], let c = sendBack15.checks[id], !due(r, c.gate, now) { continue }
            let failures = same ? sendBack15.reads[id]?.failures ?? 0 : 0
            if !same { sendBack15.checks[id] = ApprovalCheck(ask: ask, gate: .wait) }
            sendBack15.reads[id] = ApprovalRead(at: now, reading: true, failures: failures)
            let askHead = data.cards[id]?.head ?? approvalHead(ask.text), runner = AppModel.toolRunner
            Task {
                let read = await Task.detached { readPRMergeState(pr, runner: runner) }.value
                guard sendBack15.checks[id]?.ask == ask else { return }
                var gate = approvalGate(read, askHead: askHead)
                if case .sendBack = gate, failures >= 2 {
                    gate = .failed(String(localized: "This pull request conflicts with main, and sending it back to the builder failed twice.", table: "SendBack", bundle: .cherry))
                }
                sendBack15.checks[id] = ApprovalCheck(ask: ask, gate: gate, head: try? read.get().headRefOid)
                sendBack15.reads[id] = ApprovalRead(at: Date(), failures: failures)
                shareChecks()
                guard case .sendBack = gate else { return }
                if await sendBack(card: id, title: card.title, pr: pr, ask: ask, reason: .conflict) { return }
                // Read again shortly: the head may have moved, or the conflict cleared.
                sendBack15.checks[id] = ApprovalCheck(ask: ask, gate: .wait)
                sendBack15.reads[id] = ApprovalRead(at: Date(), failures: failures + 1)
            }
        }
    }

    /// Writes the checks for CherryAgent, so the iPad shows approvals under the same rule. Only when they changed.
    private func shareChecks() {
        let shared = shareApprovalChecks(approvalChecks(), readAt: sendBack15.reads.mapValues(\.at))
        guard shared != sendBack15.shared, let data = try? JSONEncoder().encode(shared) else { return }
        try? FileManager.default.createDirectory(at: AppModel.support, withIntermediateDirectories: true)
        if (try? data.write(to: approvalChecksFile(folder: AppModel.support), options: .atomic)) != nil { sendBack15.shared = shared }
    }

    private func due(_ r: ApprovalRead, _ gate: ApprovalGate, _ now: Date) -> Bool {
        if r.reading { return false }
        switch gate {
        case .wait, .failed: return now.timeIntervalSince(r.at) >= approvalReread
        case .ask: return now.timeIntervalSince(r.at) >= approvalRecheck
        case .sendBack: return false
        }
    }

    /// Finishes steps that failed after the builder was told, and brings the approval back when the builder pushed nothing.
    private func followSentBacks(_ data: DispatcherData, _ now: Date) {
        for (id, s) in sendBack15.followed where !sendBack15.sending.contains(id) {
            guard case .builder(let thread) = s.plan.route else { sendBack15.followed[id] = nil; continue }
            switch followSentBack(s, state: data.cards[id], thread: t3.value?.threads[thread], now: now) {
            case .landed:
                // A comment that never reached the card is still written; the column is the dispatcher's now.
                guard let left = afterLanding(s) else { sendBack15.followed[id] = nil; continue }
                sendBack15.followed[id] = left
                if let pr = data.cards[id]?.pr { Task { await finishSendBack(card: id, pr: pr, sent: left) } }
            case .wait:
                if !s.progress.complete, let pr = data.cards[id]?.pr {
                    Task { await finishSendBack(card: id, pr: pr, sent: s) }
                }
            case .noPush:
                // Followed until the card is really back: a failed move is tried again on the next look.
                let title = task(id)?.title ?? id
                Task { await bringBackApproval(card: id, title: title, head: s.plan.head) }
            }
        }
    }

    private func followHeld(_ data: DispatcherData) {
        for (id, h) in sendBack15.held where !sendBack15.sending.contains(id) {
            switch CherryCore.followHeld(h, state: data.cards[id], latestAsk: latestAsk(comments[id] ?? [])) {
            case .wait: break
            case .sendNow(let ask):
                guard let pr = data.cards[id]?.pr else { break }
                sendBack15.held[id] = nil
                let title = task(id)?.title ?? id
                Task {
                    // Not sent after all: the note goes back to its box, and the new approval shows with the action.
                    if !(await sendBack(card: id, title: title, pr: pr, ask: ask, reason: h.reason)), case .manual(let note) = h.reason, !note.isEmpty { sendBack15.notes[id] = note }
                }
            case .drop:
                // Finished or stopped: there is no approval left. The note goes to the card's comment box, where it can still be sent.
                sendBack15.held[id] = nil
                if case .manual(let note) = h.reason, !note.isEmpty, (commentDrafts[id] ?? "").isEmpty { commentDrafts[id] = note }
                say(String(localized: "\(task(id)?.title ?? id) finished or stopped before it could go back to the builder. Your note is in the card's comment box.", table: "SendBack", bundle: .cherry))
            }
        }
    }

    /// The decision screen's "Send back to the builder".
    func sendBack(_ decision: Decision) {
        guard let card = decision.card else { return }
        let note = sendBack15.notes[card.id] ?? ""
        if let problem = sendBackNoteProblem(note) { say(problem); return }
        if sample { sendBack15.notes[card.id] = nil; say(String(localized: "Sample board: nothing was sent", table: "AppMessages", bundle: .cherry)); return }
        guard onCherry, let pr = card.pr, let ask = decision.ask else { say(String(localized: "Only a card with a pull request on Cherry Flow can go back to the builder.", table: "SendBack", bundle: .cherry)); return }
        Task { await sendBack(card: card.id, title: card.title, pr: pr, ask: ask, reason: .manual(note: note)) }
    }

    private func steps(card id: String, pr: URL) -> SendBackSteps {
        let helper = helper, node = Node.find(dispatcher: folder), building = lists[.building], needs = lists[.needsYou], runner = AppModel.toolRunner, folder = folder
        return SendBackSteps(
            readPR: { await Task.detached { readPRMergeState(pr, runner: runner) }.value },
            readState: { await Task.detached { (try? readDispatcherState(folder))?.cards[id] }.value },
            tellBuilder: { thread, text in
                guard let helper, let node else { return SendBackProblem(message: String(localized: "t3ctl or node was not found, so the builder could not be told.", table: "SendBack", bundle: .cherry)) }
                do { _ = try await node.run(prompt: text) { helperSend(helper, thread: thread, promptFile: $0) }; return nil }
                catch { return SendBackProblem(message: "\(error)") }
            },
            comment: { text in
                let r = await Web.load(CherryWriter().comment(card: id, text: text))
                return r.status == 200 ? nil : SendBackProblem(message: await self.agentError(r))
            },
            moveToBuilding: {
                guard let building, let needs else { return SendBackProblem(message: String(localized: "Building is not on the board.", table: "SendBack", bundle: .cherry)) }
                // Only while the card is still in Needs you: CherryAgent checks it in the same write. A 409 means the
                // dispatcher already gave it a newer column, which stays.
                let r = await Web.load(CherryWriter().move(card: id, toList: building, ifIn: needs))
                return r.status == 200 || r.status == 409 ? nil : SendBackProblem(message: await self.agentError(r))
            })
    }

    @discardableResult
    private func sendBack(card id: String, title: String, pr: URL, ask: TrelloComment, reason: SendBackReason) async -> Bool {
        guard !sendBack15.sending.contains(id) else { return false }
        sendBack15.sending.insert(id)
        defer { sendBack15.sending.remove(id) }
        switch await performSendBack(ask: ask.text, reason: reason, steps: steps(card: id, pr: pr)) {
        case .success(let outcome):
            sendBack15.handled[id] = ask
            if case .manual = reason { sendBack15.notes[id] = nil }
            if outcome.plan.route == .later {
                sendBack15.held[id] = HeldSendBack(reason: reason, ask: ask)
                say(String(localized: "\(title) has a new commit that is being verified. It goes back to the builder as soon as that commit waits for approval.", table: "SendBack", bundle: .cherry))
                return true
            }
            sendBack15.followed[id] = SentBack(plan: outcome.plan, progress: outcome.progress, at: Date())
            let what = reason == .conflict
                ? String(localized: "\(title) conflicts with main, so it went back to the builder.", table: "SendBack", bundle: .cherry)
                : String(localized: "\(title) went back to the builder.", table: "SendBack", bundle: .cherry)
            say(([what] + outcome.warnings.map { String(localized: "Still to do: \($0)", table: "SendBack", bundle: .cherry) }).joined(separator: " "))
            hurryTrello()
            return true
        case .failure(let p):
            // A conflict that cleared, or a head that moved, needs nothing from the user: the dispatcher re-verifies.
            if reason != .conflict { say(String(localized: "Not sent back. \(p.message)", table: "SendBack", bundle: .cherry)) }
            return false
        }
    }

    /// The comment or the move failed after the builder was told: only those are tried again.
    private func finishSendBack(card id: String, pr: URL, sent: SentBack) async {
        guard !sendBack15.sending.contains(id) else { return }
        sendBack15.sending.insert(id)
        defer { sendBack15.sending.remove(id) }
        guard case .success(let outcome) = await performSendBack(ask: nil, reason: .manual(note: ""), steps: steps(card: id, pr: pr), progress: sent.progress, earlier: sent.plan),
              sendBack15.followed[id] != nil else { return }
        sendBack15.followed[id]?.progress = outcome.progress
        if outcome.progress.complete {
            // Landed already: nothing more to follow once the comment is on the card.
            if sent.progress.moved, let state = files.value?.cards[id], followSentBack(sent, state: state, thread: nil, now: Date()) == .landed { sendBack15.followed[id] = nil }
            hurryTrello()
        }
    }

    /// The builder stopped without a new commit: the card goes back to Needs you, if the dispatcher still waits for approval
    /// of that commit, and its approval shows again.
    private func bringBackApproval(card id: String, title: String, head: String) async {
        guard !sendBack15.sending.contains(id) else { return }
        sendBack15.sending.insert(id)
        defer { sendBack15.sending.remove(id) }
        let folder = folder, needs = lists[.needsYou], building = lists[.building]
        let state = await Task.detached { (try? readDispatcherState(folder))?.cards[id] }.value
        // The builder pushed after all, or the card left approval: nothing to bring back.
        guard state?.phase == .approval, let h = state?.head, h.hasPrefix(head) || head.hasPrefix(h) else { sendBack15.followed[id] = nil; return }
        guard let needs, let building else { say(String(localized: "Building is not on the board.", table: "SendBack", bundle: .cherry)); return }
        // Only from Building, where the send-back put it, in the same write.
        let r = await Web.load(CherryWriter().move(card: id, toList: needs, ifIn: building))
        guard r.status == 200 || r.status == 409 else {
            say(String(localized: "The builder of \(title) stopped without a new commit, but the card could not go back to Needs you: \(agentError(r)) It is tried again.", table: "SendBack", bundle: .cherry))
            return
        }
        sendBack15.followed[id] = nil
        sendBack15.handled[id] = nil
        if let c = sendBack15.checks[id], case .sendBack = c.gate {
            sendBack15.checks[id]?.gate = .failed(String(localized: "The builder stopped without resolving the conflicts with main.", table: "SendBack", bundle: .cherry))
        }
        if r.status == 200 { say(String(localized: "The builder of \(title) stopped without a new commit, so its approval is back in Needs you.", table: "SendBack", bundle: .cherry)) }
        hurryTrello()
    }
}
