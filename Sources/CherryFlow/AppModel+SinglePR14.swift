import CherryCore
import Foundation

// CF-277: on every look at the board, a task of a single PR deliverable that reached done opens (or finds) its repo's
// single PR and rewrites the body. One repo at a time through SinglePRSync. The PR is never merged from here: the
// production rollout card does that.

struct SinglePRState {
    let sync = SinglePRSync()
    /// Deliverable id to the done cards whose repo's single PR was written with them. Kept in memory: after a restart the
    /// next look sends them again, which reuses the saved PR and rewrites the same body.
    var seen: [String: Set<String>] = [:]
    /// Deliverable id to the done cards a running job is sending. They count as seen until it ends, then become seen
    /// (success) or not (failure, or the result was dropped).
    var running: [String: Set<String>] = [:]
    /// "deliverable|repo" to the last time `gh` failed there, so a failing repo is tried again after a pause, not every look.
    var failedAt: [String: Date] = [:]
    /// Each "deliverable|repo"'s jobs, numbered, so a queued job that a newer one covers skips its turn.
    var jobs = SinglePRJobs()
    /// Prod rollout cards currently posting a single-PR approval or change request, preventing concurrent sends.
    var rolloutSending: Set<String> = []
}

/// How long a repo whose `gh` call failed waits before the app tries it again.
private let singlePRRetry: TimeInterval = 300

extension AppModel {
    func followSinglePRs() {
        guard onCherry, !sample, let data = files.value, let lists = trello.value else { return }
        let repos = data.cards.compactMapValues(\.repo)
        let titles = Dictionary(boardCards.map { ($0.id, $0.seen.title) }, uniquingKeysWith: { a, _ in a })
        let descs = Dictionary(lists.flatMap(\.cards).map { ($0.id, $0.desc) }, uniquingKeysWith: { a, _ in a })
        let now = Date()
        for d in book.deliverables where d.isSinglePR && d.acceptedAt == nil {
            let done = Set(d.cards.keys.filter { data.cards[$0]?.phase == .done })
            let handled = (singlePR14.seen[d.id] ?? []).union(singlePR14.running[d.id] ?? [])
            let actions = singlePRStep(for: d, doneCards: done, seen: handled, repos: repos)
            let wanted = Set(actions.map { action in switch action { case .ensure(let r), .updateBody(let r): r } })
            // A repo that failed a moment ago waits; its cards stay unseen, so it is tried again after the pause.
            let due = wanted.filter { r in singlePR14.failedAt[key(d.id, r)].map { now.timeIntervalSince($0) >= singlePRRetry } ?? true }
            // The planned branch from the cards' Base line; the feature's name only when no card has one yet.
            let branch = singlePRPlannedBranch(d.cardOrder.compactMap { descs[$0] }) ?? featureBranch(d.feature)
            for repo in due.sorted() {
                // Only the cards the body will hold: a discarded or stage card is never marked as sent.
                let cards = Set(singlePRTaskCards(for: d, repo: repo, dispatcher: data))
                singlePR14.running[d.id, default: []].formUnion(cards)
                syncSinglePR(d, repo: repo, branch: branch, cards: cards, dispatcher: data, titles: titles)
            }
        }
    }

    /// The single PR failures of this deliverable, one line per repo still failing, shown beside its single PR links.
    func singlePRProblem(_ id: String) -> String? {
        guard let errors = singlePRErrors[id], !errors.isEmpty else { return nil }
        return errors.keys.sorted().compactMap { errors[$0] }.joined(separator: "\n")
    }

    /// What a helper could not do, without a single PR failure, which has its own line.
    func helperProblem(_ id: String) -> String? {
        guard let problem = jobProblems[id], !(singlePRErrors[id]?.values.contains(problem) ?? false) else { return nil }
        return problem
    }

    // MARK: CF-279 single-PR production rollout

    /// The undecided prod stage card waiting in Needs you for a single-PR deliverable, even while an earlier stage is still pending.
    func singlePRRolloutStage(_ d: Deliverable) -> Stage? {
        CherryCore.singlePRRolloutStage(for: d)
    }

    /// The active single-PR rollout ask bound to the prod card's latest `Dispatcher | Sergio ask:` comment.
    func singlePRRolloutPending(_ d: Deliverable) -> PendingSinglePRRollout? {
        guard let card = singlePRRolloutStage(d)?.card else { return nil }
        return pendingRollout(comments: cardComments(card))
    }

    /// The pending single-PR rollout summary on this deliverable's prod card, if any. Changes nothing, so views may call it.
    func singlePRRolloutChoice(_ d: Deliverable) -> SinglePRRolloutView? {
        singlePRRolloutPending(d)?.choice
    }

    /// True while the single-PR prod card is in Needs you and its comments have not been read yet.
    func singlePRRolloutLoading(_ d: Deliverable) -> Bool {
        guard let card = singlePRRolloutStage(d)?.card else { return false }
        return pendingRollout(comments: cardComments(card)) == nil && details[card]?.hasReadComments != true && comments[card] == nil
    }

    /// True while an approval or change request is currently being sent to this deliverable's prod rollout card.
    func singlePRRolloutSending(_ d: Deliverable) -> Bool {
        guard let card = singlePRRolloutStage(d)?.card else { return false }
        return singlePR14.rolloutSending.contains(card) || outbox.items.contains(where: { $0.id == card })
    }

    /// True when the shown PR approval answer already sits on the prod card after the active dispatcher ask.
    func singlePRRolloutSent(_ d: Deliverable) -> Bool {
        guard let card = singlePRRolloutStage(d)?.card,
              let pending = singlePRRolloutPending(d),
              let answer = pending.choice.approveAnswer else { return false }
        return rolloutApprovalSent(comments: cardComments(card), for: pending.ask, answer: answer)
    }

    /// The `Merged:` and deploy `Pinned:` summary of this single-PR deliverable's prod stage, once available.
    func singlePRMerged(_ d: Deliverable) -> SinglePRMergedView? {
        guard d.isSinglePR, let prod = d.stages.last(where: { $0.kind == .prod && $0.decided != .skipped }) else { return nil }
        return rolloutMerged(comments: prod.card.map { cardTexts($0) } ?? [], stageNote: prod.note)
    }

    /// Why the typed change request would be rejected or misread by the dispatcher on this active ask, or nil.
    func singlePRChangesValidationProblem(_ d: Deliverable, text: String) -> String? {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty,
              let card = singlePRRolloutStage(d)?.card,
              let pending = singlePRRolloutPending(d) else { return nil }
        if let data = files.value {
            switch answerable(card: card, dispatcher: data, comments: cardComments(card)) {
            case .yes(let window): return singlePRChangesProblem(clean, window: window)
            case .no(let why): return why
            }
        }
        return singlePRChangesProblem(clean, window: AnswerWindow(askAt: pending.ask.at))
    }

    /// Sends the rendered `approve owner/repo@sha, …` via `AnswerSender` after verifying the shown SHA and ask did not change.
    func approveSinglePRRollout(_ id: String, expected: PendingSinglePRRollout) {
        guard let d = book.deliverables.first(where: { $0.id == id }),
              let card = singlePRRolloutStage(d)?.card,
              !singlePR14.rolloutSending.contains(card),
              !outbox.items.contains(where: { $0.id == card }) else { return }
        // The whole shown summary must still match: same ask, PRs, SHAs, checks, conflicts, reviews, rules and tasks.
        guard let current = singlePRRolloutPending(d),
              current.ask == expected.ask,
              current.choice == expected.choice,
              current.choice.canApprove,
              let answer = expected.choice.approveAnswer else {
            say(String(localized: "The single PR rollout note or question changed. Review it and confirm again.", table: "SinglePRRollout", bundle: .cherry))
            loadDetails(card)
            return
        }
        if sample {
            say(String(localized: "Sample board: nothing was sent", table: "SinglePRRollout", bundle: .cherry))
            return
        }
        let from = folder, source = detailSource, store = store
        let title = d.cards[card]?.title ?? d.name
        singlePR14.rolloutSending.insert(card)
        Task {
            defer { singlePR14.rolloutSending.remove(card) }
            let result: SinglePRRolloutSendResult
            do {
                let t = try await trelloAccess()
                guard self.detailSource == source else {
                    say(String(localized: "The dispatcher folder was changed.", table: "SinglePRRollout", bundle: .cherry))
                    return
                }
                let sender = SinglePRRolloutSender(
                    reader: t.reader,
                    writer: t.writer,
                    dispatcher: { try? readDispatcherState(from) },
                    web: { await Web.load($0, store: store) },
                    pause: { try? await Task.sleep(for: .seconds($0)) }
                )
                result = await sender.sendApproval(card: card, title: title, expected: expected)
            } catch {
                say(String(localized: "Could not reach the board.", table: "SinglePRRollout", bundle: .cherry))
                return
            }
            guard detailSource == source else { return }
            switch result {
            case .sent(let window):
                recordRolloutAnswer(card: card, title: title, text: answer, window: window, from: from)
                say(String(localized: "PR approval sent. Production rollout will continue now.", table: "SinglePRRollout", bundle: .cherry))
            case .changed(let why, let fresh):
                refreshCardComments(card, comments: fresh, source: source)
                say(why)
            case .notSent(let why), .unsure(let why):
                say(why)
                if !why.contains(trelloBusy) { hurryTrello(); loadDetails(card) }
            }
        }
    }

    /// Validates and sends `changes: <text>` via `AnswerSender`, and only on confirmation runs `rejectStage` → `askForFix`.
    func requestSinglePRChanges(_ id: String, text: String, expected: PendingSinglePRRollout, onSent: @escaping @MainActor (Bool) -> Void = { _ in }) {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty,
              let answer = singlePRChangesAnswer(clean),
              let d = book.deliverables.first(where: { $0.id == id }),
              let stage = singlePRRolloutStage(d),
              let card = stage.card,
              !singlePR14.rolloutSending.contains(card),
              !outbox.items.contains(where: { $0.id == card }) else {
            onSent(false)
            return
        }
        if d.hasActiveFix {
            say(String(localized: "A fix is already under way for this deliverable. Wait for it before asking for more changes.", table: "SinglePRRollout", bundle: .cherry))
            onSent(false)
            return
        }
        guard let current = singlePRRolloutPending(d), current.ask == expected.ask else {
            say(String(localized: "The single PR rollout note or question changed. Review it and confirm again.", table: "SinglePRRollout", bundle: .cherry))
            loadDetails(card)
            onSent(false)
            return
        }
        if let problem = singlePRChangesValidationProblem(d, text: clean) {
            say(problem)
            onSent(false)
            return
        }
        if sample {
            say(String(localized: "Sample board: nothing was sent", table: "SinglePRRollout", bundle: .cherry))
            onSent(false)
            return
        }
        let from = folder, source = detailSource, store = store
        let title = d.cards[card]?.title ?? d.name
        singlePR14.rolloutSending.insert(card)
        Task {
            defer { singlePR14.rolloutSending.remove(card) }
            let result: SinglePRRolloutSendResult
            do {
                let t = try await trelloAccess()
                guard self.detailSource == source else {
                    say(String(localized: "The dispatcher folder was changed.", table: "SinglePRRollout", bundle: .cherry))
                    onSent(false)
                    return
                }
                let sender = SinglePRRolloutSender(
                    reader: t.reader,
                    writer: t.writer,
                    dispatcher: { try? readDispatcherState(from) },
                    web: { await Web.load($0, store: store) },
                    pause: { try? await Task.sleep(for: .seconds($0)) }
                )
                result = await sender.sendChanges(card: card, title: title, text: clean, expected: expected)
            } catch {
                say(String(localized: "Could not reach the board.", table: "SinglePRRollout", bundle: .cherry))
                onSent(false)
                return
            }
            guard detailSource == source else { onSent(false); return }
            switch result {
            case .sent(let window):
                recordRolloutAnswer(card: card, title: title, text: answer, window: window, from: from)
                finishStageRejection(id, text: clean, stage: stage)
                onSent(true)
            case .changed(let why, let fresh):
                refreshCardComments(card, comments: fresh, source: source)
                say(why)
                onSent(false)
            case .notSent(let why), .unsure(let why):
                say(why)
                if !why.contains(trelloBusy) { hurryTrello(); loadDetails(card) }
                onSent(false)
            }
        }
    }

    private func key(_ id: String, _ repo: String) -> String { "\(id)|\(repo)" }

    private func syncSinglePR(_ d: Deliverable, repo: String, branch: String, cards: Set<String>, dispatcher: DispatcherData, titles: [String: String]) {
        let id = d.id, sync = singlePR14.sync, job = key(id, repo)
        let number = singlePR14.jobs.start(job)
        Task {
            let result: Result<URL, Error>
            do {
                // The comment read and the gh calls wait in the same per-repo queue.
                let url = try await sync.run(repo: repo) { () async throws -> URL? in
                    if await self.singlePR14.jobs.isStale(job, number) { return nil }
                    // No verdict read, no body: a failed read fails the job before any gh call.
                    let comments = try await self.latestComments(cards)
                    return try await singlePRSyncRepo(d, repo: repo, branch: branch, dispatcher: dispatcher, titles: titles,
                                                      comments: comments, runner: AppModel.toolRunner)
                }
                // A newer job for this deliverable and repo holds these cards too: it marks them, this one records nothing.
                guard let url else { singlePR14.running[id]?.subtract(cards); return }
                result = .success(url)
            } catch { result = .failure(error) }
            singlePR14.running[id]?.subtract(cards)
            // The board changed while gh ran: this deliverable is not in the open book now. Nothing is marked seen,
            // so the cards are sent again when it comes back.
            guard book.deliverables.contains(where: { $0.id == id }) else { return }
            // An open PR whose body failed records its link first, then the failure.
            var message: String?
            edit { book in book.change(id) { d in for step in singlePRResults(result) { message = recordSinglePR(&d, repo: repo, result: step) ?? message } } }
            // CF-328: the link is saved, so the risk comment follows in the same per-repo queue.
            if case .success(let url) = result { refreshSinglePRRisk(repo: repo, url: url) }
            if let message {
                jobProblems[id] = message
                singlePRErrors[id, default: [:]][repo] = message
                singlePR14.failedAt[key(id, repo)] = Date()
            } else {
                singlePR14.seen[id, default: []].formUnion(cards)
                singlePR14.failedAt[key(id, repo)] = nil
                if let old = singlePRErrors[id]?.removeValue(forKey: repo), jobProblems[id] == old {
                    jobProblems[id] = singlePRErrors[id]?.values.sorted().first
                }
                if singlePRErrors[id]?.isEmpty == true { singlePRErrors[id] = nil }
            }
        }
    }

    /// Each card's comments read now, so the body carries the last verdict even for a card the app never opened. Throws
    /// when Trello cannot be reached or any card's comments cannot be read; the app's cached comments are never used.
    private func latestComments(_ cards: Set<String>) async throws -> [String: [TrelloComment]] {
        guard let reader = try? await trelloAccess().reader else { throw SinglePRCommentsError(card: nil) }
        var out: [String: [TrelloComment]] = [:]
        for card in cards.sorted() {
            let r = await Web.load(reader.comments(card: card))
            guard r.status == 200, let found = try? decodeComments(r.data) else { throw SinglePRCommentsError(card: card) }
            out[card] = found
        }
        return out
    }
}
