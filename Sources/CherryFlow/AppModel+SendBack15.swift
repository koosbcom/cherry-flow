import CherryCore
import Foundation

// CF-287: an "approve to ship" ask shows only once its PR was read with gh. A PR that conflicts with main goes back to the
// builder by itself; any other can go back by hand, with a note. See Sources/CherryCore/SendBack.swift for the route.

struct SendBackState {
    /// Card id to the ask its PR was read for, and what that read said.
    var checks: [String: ApprovalCheck] = [:]
    /// Cards whose send-back is on its way.
    var sending: Set<String> = []
    /// Card id to the ask already sent back, so a decision that was handled stays hidden until a new ask comes.
    var handled: [String: TrelloComment] = [:]
    var notes: [String: String] = [:]
}

struct ApprovalCheck {
    var ask: TrelloComment
    var gate: ApprovalGate
    var at: Date
    var reading = false
    /// Conflicts this app could not send back. After two, the ask shows, so a card is never hidden for good.
    var failures = 0
}

/// GitHub may still be working out whether a PR merges; its answer is read again after this.
private let approvalReread: TimeInterval = 20
/// A ready PR is read again after this, in case main moved on and it conflicts now.
private let approvalRecheck: TimeInterval = 300

extension AppModel {
    /// The decision filter: no "approve to ship" before its PR was read, none for a conflicting PR, none already sent back.
    func approvalGates() -> [String: ApprovalGate] {
        var gates: [String: ApprovalGate] = [:]
        for (id, c) in sendBack15.checks where sendBack15.handled[id] != c.ask { gates[id] = c.gate }
        return gates
    }

    /// Whether this app reads PRs before showing approvals. The sample board and Trello show them as they are.
    var gatesApprovals: Bool { onCherry && !sample }

    /// Runs after each look at the board: reads the PR of every new "approve to ship" ask, and sends a conflict back.
    func followApprovals() {
        guard gatesApprovals, let data = files.value else { return }
        let now = Date()
        for d in snapshot.decisions where d.kind == .merge {
            guard let card = d.card, let ask = d.ask, let pr = card.pr else { continue }
            if sendBack15.handled[card.id] == ask { continue }
            let old = sendBack15.checks[card.id]
            if let old, old.ask == ask, !due(old, now) { continue }
            let failures = old?.ask == ask ? old!.failures : 0
            sendBack15.checks[card.id] = ApprovalCheck(ask: ask, gate: old?.ask == ask ? old!.gate : .wait, at: now, reading: true, failures: failures)
            let id = card.id, state = data.cards[id], runner = AppModel.toolRunner
            Task {
                let read = await Task.detached { readPRMergeState(pr, runner: runner) }.value
                var gate = approvalGate(read)
                guard sendBack15.checks[id]?.ask == ask else { return }
                if case .sendBack = gate, failures >= 2 { gate = .ask }
                sendBack15.checks[id] = ApprovalCheck(ask: ask, gate: gate, at: Date(), failures: failures)
                guard case .sendBack = gate else { return }
                if await sendBack(card: id, title: card.title, pr: pr, state: state, ask: ask, reason: .conflict) { return }
                // Read again shortly: the head may have moved, or the conflict cleared.
                sendBack15.checks[id] = ApprovalCheck(ask: ask, gate: .wait, at: Date(), failures: failures + 1)
            }
        }
    }

    /// A PR still being worked out is read again soon; one shown as ready is read again now and then, since main moves on.
    private func due(_ c: ApprovalCheck, _ now: Date) -> Bool {
        if c.reading { return false }
        switch c.gate {
        case .wait: return now.timeIntervalSince(c.at) >= approvalReread
        case .ask: return now.timeIntervalSince(c.at) >= approvalRecheck
        case .sendBack: return false
        }
    }

    /// The decision screen's "Send back to the builder".
    func sendBack(_ decision: Decision) {
        guard let card = decision.card else { return }
        let note = sendBack15.notes[card.id] ?? ""
        if sample { sendBack15.notes[card.id] = nil; say(String(localized: "Sample board: nothing was sent", table: "AppMessages", bundle: .cherry)); return }
        guard onCherry, let pr = card.pr else { say(String(localized: "Only a card with a pull request on Cherry Flow can go back to the builder.", table: "SendBack", bundle: .cherry)); return }
        let state = files.value?.cards[card.id], ask = decision.ask
        Task { await sendBack(card: card.id, title: card.title, pr: pr, state: state, ask: ask, reason: .manual(note: note)) }
    }

    @discardableResult
    private func sendBack(card id: String, title: String, pr: URL, state: CardState?, ask: TrelloComment?, reason: SendBackReason) async -> Bool {
        guard !sendBack15.sending.contains(id) else { return false }
        sendBack15.sending.insert(id)
        defer { sendBack15.sending.remove(id) }
        let helper = helper, node = Node.find(dispatcher: folder), building = lists[.building], runner = AppModel.toolRunner
        let steps = SendBackSteps(
            readPR: { await Task.detached { readPRMergeState(pr, runner: runner) }.value },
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
                guard let building else { return SendBackProblem(message: String(localized: "Building is not on the board.", table: "SendBack", bundle: .cherry)) }
                let r = await Web.load(CherryWriter().move(card: id, toList: building))
                return r.status == 200 ? nil : SendBackProblem(message: await self.agentError(r))
            })
        switch await performSendBack(state: state, ask: ask?.text, reason: reason, steps: steps) {
        case .success(let outcome):
            if let ask { sendBack15.handled[id] = ask }
            if case .manual = reason { sendBack15.notes[id] = nil }
            let what = reason == .conflict
                ? String(localized: "\(title) conflicts with main, so it went back to the builder.", table: "SendBack", bundle: .cherry)
                : String(localized: "\(title) went back to the builder.", table: "SendBack", bundle: .cherry)
            say(([what] + outcome.warnings).joined(separator: " "))
            hurryTrello()
            return true
        case .failure(let p):
            // A conflict that cleared, or a head that moved, needs nothing from the user: the dispatcher re-verifies.
            if reason != .conflict { say(String(localized: "Not sent back. \(p.message)", table: "SendBack", bundle: .cherry)) }
            return false
        }
    }
}
