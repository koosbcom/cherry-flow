import CherryCore
import Foundation

// Step 13 (2026-12-14): approving, rejecting and closing a deliverable happen on its page. Passed stages keep their notes
// (How to open it); "pins differ" is chosen on the page; every way to a waiting stage leads there; a stale app says so.

extension AppModel {
    /// Keeps the note of every passed stage that has none yet, reading the card's comments once when the app holds none.
    /// Also reads the card of a stage asking about pins, so the page can show the question (never from a view's body).
    func keepStageNotes() {
        for d in book.deliverables {
            if let s = d.stuck, s.trouble == .pinsDiffer, let card = s.stage.card, pinsDifferIn(cardTexts(card)) == nil, !shipped13.asked.contains(card) {
                shipped13.asked.insert(card); loadDetails(card)
            }
            if d.isSinglePR, let prod = d.stages.last(where: { $0.kind == .prod && $0.decided != .skipped }), let card = prod.card {
                let needsAsk = prod.decided == nil && d.cards[card]?.stage == .needsYou && pendingRollout(comments: cardComments(card)) == nil
                if needsAsk, details[card]?.hasReadComments != true, !shipped13.asked.contains(card) {
                    shipped13.asked.insert(card)
                    loadDetails(card) { ok in
                        if !ok { self.shipped13.asked.remove(card) }
                    }
                }
                if d.passed(prod) {
                    let texts = cardTexts(card)
                    let raw = stageNote(card)
                    if let summary = mergedProdNote(stageNote: raw, comments: texts),
                       prod.note != summary,
                       prod.note == nil || rolloutMerged(note: prod.note ?? "") != rolloutMerged(note: summary) {
                        edit { $0.keepSinglePRProdNote(d.id, card: card, comments: texts, stageNote: raw) }
                    }
                    let currentNote = book.deliverables.first(where: { $0.id == d.id })?.stages.last(where: { $0.kind == .prod && $0.card == card })?.note ?? prod.note
                    let persisted = rolloutMerged(note: currentNote ?? "")
                    // Complete once every merged repo has its deploy pin; until then the final comments are read again
                    // every few minutes, so a repo deployed later still lands in the kept note.
                    let due = shipped13.askedRolloutMerged[card].map { Date().timeIntervalSince($0) >= 300 } ?? true
                    if !rolloutMergedComplete(persisted), due {
                        shipped13.askedRolloutMerged[card] = Date()
                        loadDetails(card) { ok in
                            if !ok {
                                self.shipped13.askedRolloutMerged[card] = nil
                            } else {
                                self.keepStageNotes()
                            }
                        }
                    }
                }
            }
            for card in d.stagesWithoutNote {
                let rawNote = stageNote(card)
                if rawNote.isEmpty {
                    if details[card]?.hasReadComments != true, !shipped13.asked.contains(card) {
                        shipped13.asked.insert(card)
                        loadDetails(card) { ok in
                            if ok { self.keepStageNotes() }
                        }
                    }
                    continue
                }
                let isSingleProd = d.isSinglePR && d.stages.contains(where: { $0.kind == .prod && $0.card == card })
                let note = isSingleProd ? withMergedLines(note: rawNote, comments: cardTexts(card)) : rawNote
                edit { $0.keepNote(d.id, card: card, text: note) }
            }
        }
    }

    /// The pins question of the stage asking him about pins, from the comments the app holds. Changes nothing, so views may call it.
    func pinsDiffer(_ d: Deliverable) -> PinsDiffer? {
        guard let s = d.stuck, s.trouble == .pinsDiffer, let card = s.stage.card else { return nil }
        return pinsDifferIn(cardTexts(card))
    }

    /// "Ship it anyway…": the reason and the commits prod would ship go to the card; the vault records both.
    func shipAnyway(_ id: String, reason: String) {
        let why = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !why.isEmpty, let d = book.deliverables.first(where: { $0.id == id }), let s = d.stuck, s.trouble == .pinsDiffer, let card = s.stage.card else { return }
        guard let p = pinsDiffer(d), !p.would.isEmpty else { say(String(localized: "The card does not say which commits prod would ship, so there is nothing to ship. Test it again from local instead.", table: "AppMessages", bundle: .cherry)); return }
        Task {
            guard await postComment(card, shipAnywayAnswer(reason: why, pins: p.would)) else { return }
            edit { $0.shipAnyway(id, reason: why, pins: p.would, now: Date()) }
            if let after = book.deliverables.first(where: { $0.id == id }) {
                let eid = "stage/\(id)/\(s.stage.kind.rawValue)/\(s.stage.round)/ship-anyway"
                vaultAdd(VaultEvent(id: eid, project: after.project, message: "\(after.feature): \(s.stage.kind.rawValue) ships other commits",
                                    changes: [.log(line: decisionLine(at: Date(), card: after.feature, what: "\(s.stage.kind.rawValue) shipped anyway",
                                                                      text: "\(why). \(shortPins(p.would)) instead of \(shortPins(p.approved))", id: eid), id: eid)], at: Date()))
            }
            say(String(localized: "Sent: the stage ships \(shortPins(p.would)), then asks you to test it.", table: "AppMessages", bundle: .cherry))
        }
    }

    /// "Test it again from local": prod goes to Backlog, then every stage starts again on fresh cards.
    func testAgain(_ id: String) {
        guard let d = book.deliverables.first(where: { $0.id == id }), let s = d.stuck, s.trouble == .pinsDiffer, let card = s.stage.card else { return }
        Task {
            guard await postComment(card, testAgainAnswer) else { return }
            restartFromLocal(id)
        }
    }

    /// The deliverable page, from a decision or a card.
    func openDeliverable(_ id: String) {
        pickedDeliverable = id
        openTask = nil
        screen = .deliverables
    }

    // MARK: A stale build

    /// The commit this copy of the app was built from, written by build-app.sh.
    var builtCommit: String? { Bundle.main.object(forInfoDictionaryKey: "CherryFlowCommit") as? String }
    /// The repo it was built from: its git folder since CF-355, its work tree before.
    var builtRepo: String? { Bundle.main.object(forInfoDictionaryKey: "CherryFlowRepo") as? String }

    /// True when the repo's main has commits this build lacks, unless main's tip is the merge that brought the build in.
    var buildIsStale: Bool {
        CherryCore.buildIsStale(built: builtCommit, head: shipped13.mainHead, mainInBuild: shipped13.mainInBuild, mergedByHead: shipped13.mergedByHead)
    }

    /// UserDefaults key: the `main` head the stale banner was closed for, so it stays closed after a restart.
    static let dismissedStaleHeadKey = "dismissedStaleBuildHead"

    /// The bottom banner: stale, and not closed for this head of `main`.
    var staleBannerShows: Bool {
        CherryCore.staleBannerShows(stale: buildIsStale, head: shipped13.mainHead,
                                    dismissedHead: shipped13.dismissedHead ?? UserDefaults.standard.string(forKey: Self.dismissedStaleHeadKey))
    }

    /// Closes the stale banner until `main` moves to a new commit.
    func dismissStaleBanner() {
        guard let head = shipped13.mainHead else { return }
        UserDefaults.standard.set(head, forKey: Self.dismissedStaleHeadKey)
        shipped13.dismissedHead = head
    }

    /// Reads main of the repo the app was built from at launch, then at most every 5 minutes, off the main actor.
    func checkBuild(now: Date = Date()) {
        guard !sample, let repo = builtRepo, builtCommit != nil, now.timeIntervalSince(shipped13.checkedAt) >= 300 else { return }
        shipped13.checkedAt = now
        let built = builtCommit ?? ""
        Task.detached {
            let r = readMainForBuild(built: built, repo: URL(fileURLWithPath: repo), runner: ProcessRunner())
            await MainActor.run {
                self.shipped13.mainHead = r.head
                self.shipped13.mainInBuild = r.mainInBuild
                self.shipped13.mergedByHead = r.mergedByHead
            }
        }
    }
}

/// What step 13 keeps between looks.
struct Shipped13State {
    /// Stage cards whose comments were asked for once, to find a note or a pins question.
    var asked: Set<String> = []
    /// Completed single-PR prod cards whose final comments were refreshed to persist `Merged:` and deploy `Pinned:`.
    /// Each one maps to when it was last read, so an incomplete one is read again after a pause.
    var askedRolloutMerged: [String: Date] = [:]
    var mainHead: String?
    /// Whether the build holds every commit of `mainHead`; nil when git could not say.
    var mainInBuild: Bool?
    /// Whether `mainHead` is the merge that brought the build in; nil when not asked or git could not say.
    var mergedByHead: Bool?
    /// The head the banner was closed for this run; the observed copy of the UserDefaults value, so the view redraws.
    var dismissedHead: String?
    var checkedAt = Date.distantPast
}
