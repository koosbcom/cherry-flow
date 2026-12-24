import CherryCore
import Foundation

// CF-287 & CF-494: "Send back to the builder" on an approval, both manual and automatic on merge conflict. The builder
// gets its turn in its own thread, the card leaves Needs you, and the send-back is followed across restarts until the
// dispatcher shows it took effect. See Sources/CherryCore/SendBack.swift and ConflictGate.swift for the rules.

struct SendBackState {
    /// Followed, held and owed send-backs, saved to send-backs.json.
    var ledger = SendBackLedger()
    var loaded = false
    /// What is on disk, so a failed write is tried again.
    var saved = SendBackLedger()
    /// Cards whose send-back is on its way.
    var sending: Set<String> = []
    /// Cards whose owed comment is on its way. Apart from `sending`, so an owed comment never holds up the card's return.
    var posting: Set<String> = []
    /// A step that failed is tried again only after this, so a broken agent does not repeat the same message every look.
    var retryAt: [String: Date] = [:]
    var postAt: [String: Date] = [:]
    var notes: [String: String] = [:]
    /// CF-494: when each base branch tip was last polled, and when each card is next due for a conflict check.
    /// Observed base branch SHAs live in `ledger.baseHeads` (persisted in `send-backs.json` for Mac and iPad).
    /// Automatic checks share `sending` with manual send-backs and deliveries.
    var baseHeadsCheckedAt: [String: Date] = [:]
    var baseHeadsChecking: Set<String> = []
    /// Monotonic update counter per `<repo>#<branch>` so late async base-head responses never overwrite newer updates (F7).
    var baseHeadEpoch: [String: UInt64] = [:]
    var conflictCheckedAt: [String: Date] = [:]
    /// When a question whose PR could not be read is due again.
    var questionCheckAt: [String: Date] = [:]
}

/// How long a failed step waits before it is tried again.
let sendBackRetry: TimeInterval = 60

struct AppThreadCommands {
    let native: SocketNativeThreadClient
    let runner: ProcessRunner
    let t3: T3ThreadCommand?

    init(thread: String, store: CardStore, helper: HelperSetup?, dispatcher: String) {
        native = SocketNativeThreadClient(store: store)
        switch threadEngine(thread) {
        case .native:
            runner = ProcessRunner()
            t3 = nil
        case .t3:
            if let helper, let node = Node.find(dispatcher: dispatcher) {
                runner = ProcessRunner(environment: ProcessInfo.processInfo.environment.merging(["PATH": node.path]) { $1 })
                t3 = T3ThreadCommand(node: node.tool, t3ctl: helper.t3ctl)
            } else {
                runner = ProcessRunner()
                t3 = nil
            }
        }
    }
}

extension AppModel {
    /// The send-back waiting for this card's next approval, if any.
    func heldSendBack(_ card: String) -> HeldSendBack? { sendBack15.ledger.held[card] }

    /// Drops a held send-back; its note goes back into the box.
    func cancelHeld(_ card: String) {
        guard let h = sendBack15.ledger.held[card] else { return }
        updateLedger { $0.held[card] = nil; $0.handled[card] = nil }
        if !h.note.isEmpty { sendBack15.notes[card] = h.note }
    }

    /// CF-312: the card was marked delivered. This board's send-backs for it are no longer followed or held.
    func forgetSendBacks(_ card: String, board: String, builder: String?) {
        updateLedger { $0.delivered(card, board: board, builder: builder) }
    }

    /// The decision screen offers the send-back where it works: an approval on Cherry Flow, or the sample board.
    func canSendBack(_ d: Decision) -> Bool { d.canSendBack && (sample || (onCherry && d.card?.pr != nil)) }

    var followsSendBacks: Bool { onCherry && !sample }

    private func loadLedger() {
        guard !sendBack15.loaded else { return }
        sendBack15.loaded = true
        let file = sendBackLedgerFile(folder: AppModel.support)
        if let data = try? Data(contentsOf: file), let ledger = try? JSONDecoder().decode(SendBackLedger.self, from: data) {
            sendBack15.ledger = ledger; sendBack15.saved = ledger
        }
    }

    /// Changes the ledger and saves it, so a restart picks up where this left off. False when it could not be saved; a
    /// later change or look tries again.
    @discardableResult
    func updateLedger(_ change: (inout SendBackLedger) -> Void) -> Bool {
        loadLedger()
        change(&sendBack15.ledger)
        return saveLedger()
    }

    @discardableResult
    private func saveLedger() -> Bool {
        let l = sendBack15.ledger
        guard l != sendBack15.saved else { return true }
        do {
            try FileManager.default.createDirectory(at: AppModel.support, withIntermediateDirectories: true)
            try JSONEncoder().encode(l).write(to: sendBackLedgerFile(folder: AppModel.support), options: .atomic)
            sendBack15.saved = l
            return true
        } catch {
            return false
        }
    }

    private func due(_ id: String, _ now: Date) -> Bool {
        !sendBack15.sending.contains(id) && (sendBack15.retryAt[id].map { now >= $0 } ?? true)
    }

    /// Runs after each look at the board.
    func followSendBacks() {
        guard followsSendBacks else { return }
        loadLedger()
        saveLedger()
        guard let data = files.value else { return }
        let now = Date()
        followSentBacks(data, now)
        followHeld(data, now)
        payOwed(now)
        checkApprovalConflicts(data, now)
        checkQuestionConflicts(data, now)
    }

    /// Finishes steps that failed after the builder was told, and brings the approval back when the builder pushed nothing.
    private func followSentBacks(_ data: DispatcherData, _ now: Date) {
        let here = "\(store)" // CF-312 F10: another board's entries under the same card id are left alone
        for (id, s) in sendBack15.ledger.followed where due(id, now) && sendBackEntryHere(s.board, current: here) {
            guard case .builder(let thread) = s.plan.route else { updateLedger { $0.followed[id] = nil }; continue }
            switch followSentBack(s, state: data.cards[id], thread: t3.value?.threads[thread], now: now) {
            case .landed:
                // The column is the dispatcher's now; a comment that never reached the card is still owed.
                updateLedger { $0.finish(id) }
            case .wait:
                if !s.progress.complete, let pr = data.cards[id]?.pr { Task { await finishSendBack(card: id, pr: pr, sent: s) } }
            case .noPush:
                let title = task(id)?.title ?? id
                Task { await bringBackApproval(card: id, title: title, head: s.plan.head) }
            }
        }
    }

    private func followHeld(_ data: DispatcherData, _ now: Date) {
        let here = "\(store)" // CF-312 F10: another board's held send-back is neither sent, dropped nor put in a draft here
        for (id, h) in sendBack15.ledger.held where due(id, now) && sendBackEntryHere(h.board, current: here) {
            switch CherryCore.followHeld(h, state: data.cards[id], latestAsk: latestAsk(comments[id] ?? [])) {
            case .wait: break
            case .sendNow(let ask):
                guard let pr = data.cards[id]?.pr else { break }
                let title = task(id)?.title ?? id
                // Stays held until it goes: a failure is tried again on a later look, on the same thread.
                Task { await sendBack(card: id, title: title, pr: pr, ask: ask, note: h.note) }
            case .drop:
                // Finished or stopped: there is no approval left. The note goes to the card's comment box, below any text
                // already there.
                updateLedger { $0.held[id] = nil; $0.handled[id] = nil }
                let title = task(id)?.title ?? id
                guard !h.note.isEmpty else {
                    say(String(localized: "\(title) finished or stopped before it could go back to the builder.", table: "SendBack", bundle: .cherry)); continue
                }
                let hadDraft = !(commentDrafts[id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                commentDrafts[id] = draftWithNote(existing: commentDrafts[id], note: h.note)
                say(hadDraft
                    ? String(localized: "\(title) finished or stopped before it could go back to the builder. Your note is in the card's comment box, below the comment you were writing.", table: "SendBack", bundle: .cherry)
                    : String(localized: "\(title) finished or stopped before it could go back to the builder. Your note is in the card's comment box.", table: "SendBack", bundle: .cherry))
            }
        }
    }

    /// Comments of finished send-backs that never reached the card, oldest first, each removed once posted. Only the
    /// comment is repeated, never the builder's turn. Kept apart from the card's other steps, which it never holds up.
    private func payOwed(_ now: Date) {
        for (id, queue) in sendBack15.ledger.owed where !sendBack15.posting.contains(id) && (sendBack15.postAt[id].map { now >= $0 } ?? true) {
            guard let text = queue.first else { continue }
            sendBack15.posting.insert(id)
            Task {
                defer { sendBack15.posting.remove(id) }
                let r = await Web.load(CherryWriter().comment(card: id, text: text))
                if r.status == 200 { updateLedger { $0.posted(id, text) }; hurryTrello() } else { sendBack15.postAt[id] = Date().addingTimeInterval(sendBackRetry) }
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
        loadLedger()
        Task { await sendBack(card: card.id, title: card.title, pr: pr, ask: ask, note: note) }
    }

    /// `since` is the id of the approval-ask comment the send-back was made for: every move depends on it.
    func steps(card id: String, pr: URL, since: String?) -> SendBackSteps {
        let helper = helper, building = lists[.building], needs = lists[.needsYou], runner = AppModel.toolRunner, folder = folder, board = store
        return SendBackSteps(
            readPR: { await Task.detached { readPRMergeState(pr, runner: runner) }.value },
            readState: { await Task.detached { (try? readDispatcherState(folder))?.cards[id] }.value },
            tellBuilder: { thread, text in
                let commands = AppThreadCommands(thread: thread, store: board, helper: helper, dispatcher: folder)
                do {
                    _ = try await threadAction(.send(text), thread: thread, native: commands.native, runner: commands.runner, t3: commands.t3)
                    return nil
                } catch {
                    let message = threadEngine(thread) == .native
                        ? String(localized: "CherryAgent could not send the message: \(String(describing: error))", table: "SendBack", bundle: .cherry)
                        : String(describing: error)
                    return SendBackProblem(message: message)
                }
            },
            comment: { text in
                let r = await Web.load(CherryWriter().comment(card: id, text: text), store: board)
                return r.status == 200 ? nil : SendBackProblem(message: await self.agentError(r))
            },
            moveToBuilding: {
                guard let building, let needs else { return SendBackProblem(message: String(localized: "Building is not on the board.", table: "SendBack", bundle: .cherry)) }
                // Only while the card is still in Needs you and the dispatcher has not commented since the clicked approval:
                // CherryAgent checks both in the same write. A 409 means the dispatcher moved on; its column stays.
                let r = await Web.load(CherryWriter().move(card: id, toList: building, ifIn: needs, since: since), store: board)
                return sendBackMove(status: r.status) == .failed ? SendBackProblem(message: await self.agentError(r)) : nil
            })
    }

    /// One send-back, from a click or from a held one whose approval came. A held one stays held until the builder has it.
    private func sendBack(card id: String, title: String, pr: URL, ask: TrelloComment, note: String) async {
        // CF-312: never on a card being marked delivered, or already Done that way.
        guard !sendBack15.sending.contains(id), !sendBackBlocked(id, delivering: deliveringHere, delivered: deliveryHolds) else { return }
        sendBack15.sending.insert(id)
        defer { sendBack15.sending.remove(id) }
        let wasHeld = sendBack15.ledger.held[id] != nil
        let board = "\(store)" // CF-312: the entries name their board, so a same-id card elsewhere is not touched
        var steps = steps(card: id, pr: pr, since: ask.id)
        // The follow-up is saved before the card leaves Needs you.
        steps.record = { plan, progress in
            await MainActor.run {
                self.updateLedger {
                    $0.held[id] = nil
                    $0.handled[id] = ask
                    $0.followed[id] = SentBack(plan: plan, progress: progress, at: $0.followed[id]?.at ?? Date(), board: $0.followed[id]?.board ?? board)
                }
            }
        }
        switch await performSendBack(ask: ask.text, note: note, steps: steps) {
        case .success(let outcome):
            sendBack15.notes[id] = nil
            sendBack15.retryAt[id] = nil
            if outcome.plan.route == .later {
                // Asked on an older head, or the card is busy with a question: it waits for the next approval ask.
                updateLedger { $0.held[id] = HeldSendBack(note: note, ask: ask, board: board); $0.handled[id] = ask }
                if !wasHeld { say(String(localized: "\(title) is not waiting for approval of this commit any more. It goes back to the builder, in the same thread, as soon as the dispatcher asks for approval again.", table: "SendBack", bundle: .cherry)) }
                return
            }
            updateLedger {
                $0.held[id] = nil
                $0.handled[id] = ask
                $0.followed[id] = SentBack(plan: outcome.plan, progress: outcome.progress, at: $0.followed[id]?.at ?? Date(), board: $0.followed[id]?.board ?? board)
            }
            say(([String(localized: "\(title) went back to the builder.", table: "SendBack", bundle: .cherry)]
                 + outcome.warnings.map { String(localized: "Still to do: \($0)", table: "SendBack", bundle: .cherry) }).joined(separator: " "))
            hurryTrello()
        case .failure(let p):
            if wasHeld {
                // Its approval shows again, with the send-back's state and "Cancel it".
                updateLedger { $0.held[id]?.failure = p.message }
                sendBack15.retryAt[id] = Date().addingTimeInterval(sendBackRetry)
                say(String(localized: "\(title) could not go back to the builder yet: \(p.message) It is tried again.", table: "SendBack", bundle: .cherry))
            } else {
                say(String(localized: "Not sent back. \(p.message)", table: "SendBack", bundle: .cherry))
            }
        }
    }

    /// The comment or the move failed after the builder was told: only those are tried again.
    private func finishSendBack(card id: String, pr: URL, sent: SentBack) async {
        // CF-312: never on a card being marked delivered, or already Done that way.
        guard !sendBack15.sending.contains(id), !sendBackBlocked(id, delivering: deliveringHere, delivered: deliveryHolds) else { return }
        sendBack15.sending.insert(id)
        defer { sendBack15.sending.remove(id) }
        var steps = steps(card: id, pr: pr, since: sendBack15.ledger.handled[id]?.id)
        steps.record = { _, _ in await MainActor.run { self.saveLedger() } }
        guard case .success(let outcome) = await performSendBack(ask: nil, note: "", steps: steps, progress: sent.progress, earlier: sent.plan),
              sendBack15.ledger.followed[id] != nil else { return }
        updateLedger { $0.followed[id]?.progress = outcome.progress }
        if outcome.progress.complete { hurryTrello() } else { sendBack15.retryAt[id] = Date().addingTimeInterval(sendBackRetry) }
    }

    /// The builder stopped without a new commit: re-validate PR conflicts first (CF-494 F3). If mergeable, the card goes
    /// back to Needs you and its approval shows again; if still conflicting, the approval stays suspended and the user gets
    /// a structured help request listing every conflicting file and each side's intent.
    private func bringBackApproval(card id: String, title: String, head: String) async {
        guard !sendBack15.sending.contains(id), !sendBackBlocked(id, delivering: deliveringHere, delivered: deliveryHolds) else { return }
        sendBack15.sending.insert(id)
        defer { sendBack15.sending.remove(id) }
        let folder = folder, needs = lists[.needsYou], building = lists[.building]
        // Nil when state.json could not be read: that decides nothing, the next look tries again.
        let read: CardState?? = await Task.detached { () -> CardState?? in
            do { return .some(try readDispatcherState(folder).cards[id]) } catch { return nil }
        }.value
        switch bringBackStep(read: read, head: head) {
        case .retry:
            sendBack15.retryAt[id] = Date().addingTimeInterval(sendBackRetry)
        case .landed:
            updateLedger { $0.finish(id) }
        case .move:
            guard let needs, let building else {
                sendBack15.retryAt[id] = Date().addingTimeInterval(sendBackRetry)
                say(String(localized: "Building is not on the board.", table: "SendBack", bundle: .cherry)); return
            }
            let state = read.flatMap { $0 }
            let handledAsk = sendBack15.ledger.handled[id]
            let before = baseHeadMark()
            switch await recheckNoPushConflictForCard(id: id, state: state, head: head, ask: handledAsk) {
            case .retry(let wait):
                sendBack15.retryAt[id] = Date().addingTimeInterval(wait)
                return
            case .landed:
                updateLedger { $0.finish(id) }
                return
            case .mergeable(let verifiedHead, let baseBranch, let baseHead):
                let boardHere = "\(store)"
                var verifiedBase: String?
                if let pr = state?.pr {
                    guard let resolved = await reconcileApprovalBaseHead(pr: pr, repo: state?.repo, baseBranch: baseBranch, baseRefOid: baseHead, before: before, board: boardHere) else {
                        sendBack15.retryAt[id] = Date().addingTimeInterval(15)
                        return
                    }
                    verifiedBase = resolved
                }
                // Only from Building, where the send-back put it, and only while the approval being restored is still the
                // dispatcher's latest word, in the same write.
                let r = await Web.load(CherryWriter().move(card: id, toList: needs, ifIn: building, since: sendBack15.ledger.handled[id]?.id))
                let move = sendBackMove(status: r.status)
                guard move != .failed else {
                    sendBack15.retryAt[id] = Date().addingTimeInterval(sendBackRetry)
                    say(String(localized: "The builder of \(title) stopped without a new commit, but the card could not go back to Needs you: \(agentError(r)) It is tried again.", table: "SendBack", bundle: .cherry))
                    return
                }
                updateLedger { ledger in
                    ledger.finish(id)
                    ledger.handled[id] = nil
                    ledger.conflictHelp[id] = nil
                    ledger.conflictAutoSent[id] = nil
                    if move == .moved, let pr = state?.pr, let handledAsk, let verifiedBase {
                        let candidate = ApprovalVerification(pr: pr, head: verifiedHead, ask: handledAsk, baseBranch: baseBranch, baseHead: verifiedBase, verifiedAt: Date(), board: boardHere)
                        let slug = state?.repo ?? prRepoSlug(pr) ?? ""
                        let latest = slug.isEmpty ? nil : ledger.baseHeads[baseHeadKey(repo: slug, branch: baseBranch)]
                        ledger.verifiedApprovals[id] = (latest.map { candidate.matchesBaseHead($0) } ?? true) ? candidate : nil
                    } else {
                        ledger.verifiedApprovals[id] = nil
                    }
                }
                if move == .moved { say(String(localized: "The builder of \(title) stopped without a new commit, so its approval is back in Needs you.", table: "SendBack", bundle: .cherry)) }
                hurryTrello()
            case .stillConflicting(var help):
                let r = await Web.load(CherryWriter().move(card: id, toList: needs, ifIn: building, since: sendBack15.ledger.handled[id]?.id))
                let move = sendBackMove(status: r.status)
                guard move != .failed else {
                    sendBack15.retryAt[id] = Date().addingTimeInterval(sendBackRetry)
                    say(String(localized: "The builder of \(title) stopped without a new commit, but the card could not go back to Needs you: \(agentError(r)) It is tried again.", table: "SendBack", bundle: .cherry))
                    return
                }
                if move == .moved {
                    let posted = await Web.load(CherryWriter().comment(card: id, text: help.helpText)).status == 200
                    help.commented = posted
                    updateLedger {
                        $0.finish(id)
                        $0.handled[id] = nil
                        $0.verifiedApprovals[id] = nil
                        $0.conflictHelp[id] = help
                        if !posted { $0.owed[id, default: []].append(help.helpText) }
                    }
                    say(conflictHelpNotice(title: title, help: help))
                } else {
                    updateLedger { $0.finish(id); $0.handled[id] = nil; $0.verifiedApprovals[id] = nil }
                }
                hurryTrello()
            }
        }
    }

}
