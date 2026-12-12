import CherryCore
import Foundation
import Observation

/// The board as last read from the Mac, the decisions waiting for the user, and the moves, comments, answers and ideas sent
/// from the iPad. The board and the snapshot are read again on launch, each time the app comes to the front and on pull to
/// refresh: no timer, push or background refresh.
@MainActor @Observable
final class RemoteBoardModel {
    /// Every request gets this long, whatever the connection says, so a stalled answer never leaves the iPad waiting.
    static let timeout: Duration = .seconds(20)

    private(set) var board: RemoteBoard?
    private(set) var lastUpdated: Date?
    /// Why the last refresh failed, or nil when it worked.
    private(set) var problem: String?
    private(set) var refreshing = false
    /// Cards with a move or a comment on the way.
    private(set) var busyCards: Set<String> = []
    /// The latest outcome per card ("Moved to …", "Not moved. …"), and the latest of all for the board.
    private(set) var notices: [String: String] = [:]
    private(set) var notice: String?
    private(set) var comments: [String: [TrelloComment]] = [:]
    private(set) var commentsProblem: [String: String] = [:]
    var commentDrafts: [String: String] = [:]

    /// GET remote/snapshot as last read: running and stuck flags, and the decisions.
    private(set) var snapshot: RemoteSnapshot?
    /// Why the last snapshot read failed, or nil.
    private(set) var snapshotProblem: String?
    /// The decisions shown, set on each refresh: an answered one leaves on the refresh after its 200.
    private(set) var decisions: [RemoteSnapshot.Decision] = []
    /// Answers on their way, the Mac's 5-second outbox, kept in memory only.
    private(set) var answers = RemoteAnswers()
    var answerDrafts: [String: String] = [:]
    /// The latest word per decision: a refusal, "Answer sent…", or why an answer came back.
    private(set) var answerNotes: [String: String] = [:]
    private(set) var ideaSending = false
    /// Answers given back after their question left the list: shown apart until dismissed.
    private(set) var returned: [ReturnedAnswer] = []
    /// Cards whose note says why an answer came back (rather than that it went).
    private var givenBack: Set<String> = []
    private var snapshotReads = SnapshotReads()

    /// Known only to this run of the app: a drop that does not carry it came from somewhere else.
    let dragToken = UUID().uuidString

    private let agent: @MainActor () -> RemoteAgent?
    private var noticeTask: Task<Void, Never>?
    /// A refresh asked for while one was running: that one reads again when it finishes, so the newer state is shown.
    private var refreshAgain = false
    /// Bumped by each comment read and each comment sent, per card; a read whose number is no longer current is dropped.
    private var commentReads: [String: Int] = [:]
    /// Confirmed moves that a board read sent before them must not undo.
    private var confirmed = ConfirmedMoves()

    init(agent: @escaping @MainActor () -> RemoteAgent?) { self.agent = agent }

    /// "Last updated 14:05" after a read that worked, "Couldn't reach your Mac" (and when the board shown is from) after one that did not.
    var statusLine: String {
        let time = lastUpdated.map { $0.formatted(date: .omitted, time: .shortened) }
        if let problem { return time.map { "\(problem) · Last updated \($0)" } ?? problem }
        // The board is fresh but the flags are not: say so, since their badges are hidden until a read works.
        if let time, snapshot != nil, snapshotProblem != nil { return "Last updated \(time) · Running and stuck could not be read" }
        if let time { return "Last updated \(time)" }
        return refreshing ? "Reading the board…" : ""
    }

    func refresh() async {
        guard !refreshing else { refreshAgain = true; return }
        refreshing = true
        defer { refreshing = false }
        repeat {
            refreshAgain = false
            async let snapshot: Void = readSnapshot()
            await readBoard()
            await snapshot
        } while refreshAgain
    }

    private func readSnapshot() async {
        guard let agent = agent() else { snapshotProblem = "Couldn't reach your Mac"; return }
        let mine = snapshotReads.start()
        let r = await Self.send(agent, RemoteSnapshot.request)
        // A reply that comes back after a newer one was shown says nothing new.
        guard snapshotReads.take(mine) else { return }
        switch r.status {
        case 200?:
            if let s = try? RemoteSnapshot(data: r.data) { show(s) } else { snapshotProblem = "Your Mac sent decisions this iPad could not read" }
        case 401?: snapshotProblem = "Your Mac no longer accepts this iPad. Pair it again."
        case nil: snapshotProblem = "Couldn't reach your Mac"
        case let s?: snapshotProblem = "Your Mac answered with error \(s)"
        }
    }

    /// Shows the newest snapshot. An answer given back on a question that has now left the list moves to `returned`, with its
    /// text and why, so neither is lost with the row.
    private func show(_ s: RemoteSnapshot) {
        let before = decisions
        snapshot = s; snapshotProblem = nil
        answers.seen(s)
        decisions = answers.waiting(s)
        for d in before where !decisions.contains(where: { $0.card == d.card }) {
            // A reason it came back, or text typed and not sent yet: both stay readable once the row is gone.
            let draft = answerDrafts[d.card] ?? ""
            let why = givenBack.contains(d.card) ? answerNotes[d.card] : nil
            if why != nil || !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                returned.append(ReturnedAnswer(card: d.card, title: d.title, question: d.question, text: draft,
                                               why: why ?? "The question left the list before this answer was sent."))
            }
            answerNotes[d.card] = nil; answerDrafts[d.card] = nil; givenBack.remove(d.card)
        }
    }

    func dismiss(_ r: ReturnedAnswer) { returned.removeAll { $0.id == r.id } }

    /// The running and stuck flags the Mac shows for a card.
    /// Nil while the last snapshot read failed, so no badge from an older read is shown as current.
    func flags(_ card: String) -> RemoteSnapshot.Card? { snapshotProblem == nil ? snapshot?.card(card) : nil }

    /// Every project on the board, for the idea's project picker.
    var projects: [String] {
        guard let board else { return [] }
        return Set((board.columns.flatMap(\.cards) + board.offBoard).map(\.project)).filter { !$0.isEmpty }.sorted()
    }

    private func readBoard() async {
        guard let agent = agent() else { problem = "Couldn't reach your Mac"; return }
        let read = confirmed.startRead()
        let r = await Self.send(agent, RemoteBoard.boardRequest)
        switch r.status {
        case 200?:
            if let b = try? RemoteBoard(lists: r.data, now: Date()) {
                board = confirmed.settle(b, read: read); lastUpdated = Date(); problem = nil
            } else { problem = "Your Mac sent a board this iPad could not read" }
        case 401?: problem = "Your Mac no longer accepts this iPad. Pair it again."
        case nil: problem = "Couldn't reach your Mac"
        case let s?: problem = "Your Mac answered with error \(s)"
        }
    }

    /// The card as the board has it now, Backlog and Discarded included.
    func current(_ card: RemoteCard) -> RemoteCard { board?.card(card.id) ?? card }

    /// The moves offered for a card: the Mac's rules, from where the card is now, to lists the board has.
    func moves(for card: RemoteCard) -> [ListKind] { board?.moves(for: current(card)) ?? [] }

    /// The card's latest 50 comments, read each time its sheet opens.
    func loadComments(_ card: String) async {
        guard let agent = agent() else { commentsProblem[card] = "Couldn't reach your Mac"; return }
        let mine = (commentReads[card] ?? 0) + 1
        commentReads[card] = mine
        let r = await Self.send(agent, RemoteBoard.commentsRequest(card: card))
        guard commentReads[card] == mine else { return } // a comment was sent meanwhile: this read may not have it
        if r.status == 200, let found = try? decodeComments(r.data) {
            comments[card] = found; commentsProblem[card] = nil
        } else {
            commentsProblem[card] = "The comments could not be read"
        }
    }

    /// The Move buttons, the menu and a drop all end here, so they send the same request and say the same thing.
    /// Returns whether a move was sent.
    @discardableResult func move(_ card: RemoteCard, to kind: ListKind) -> Bool {
        let card = current(card)
        guard !busyCards.contains(card.id), let board else { return false }
        guard let request = board.moveRequest(card, to: kind) else {
            if RemoteBoard.moves(for: card).contains(kind) { say("Not moved. \(kind.rawValue) is not on the board.", card: card.id) }
            return false
        }
        guard let agent = agent() else { say("Not moved. Couldn't reach your Mac.", card: card.id); return false }
        busyCards.insert(card.id)
        Task {
            let r = await Self.send(agent, request)
            if r.status == 200 {
                confirmed.confirm(card.id, from: card.list, to: kind)
                self.board?.applyMove(card.id, to: kind)
            }
            busyCards.remove(card.id)
            say(RemoteBoard.moveMessage(status: r.status, data: r.data, to: kind), card: card.id)
            if r.status == 200 { await refresh() }
        }
        return true
    }

    /// A drop on a column: taken only when it is this board's own drag and the column is one of the card's moves.
    /// Anything else does nothing.
    func dropped(_ payloads: [String], on kind: ListKind) -> Bool {
        guard payloads.count == 1, let id = RemoteBoard.draggedCard(payloads[0], token: dragToken), let card = board?.card(id),
              moves(for: card).contains(kind) else { return false }
        return move(card, to: kind)
    }

    func sendComment(on card: String) {
        let text = commentDrafts[card] ?? ""
        guard !busyCards.contains(card) else { return }
        if let problem = RemoteBoard.commentProblem(text) { say(problem, card: card); return }
        guard let request = RemoteBoard.commentRequest(card: card, text: text) else { return }
        guard let agent = agent() else { say("Not sent. Couldn't reach your Mac.", card: card); return }
        busyCards.insert(card)
        Task {
            let r = await Self.send(agent, request)
            if r.status == 200 {
                commentReads[card, default: 0] += 1 // a read still on its way started before this comment
                // Only the text that was sent is cleared; anything typed since stays.
                if commentDrafts[card] == text { commentDrafts[card] = nil }
                comments[card, default: []].insert(TrelloComment(at: Date(), text: text.trimmingCharacters(in: .whitespacesAndNewlines)), at: 0)
            }
            busyCards.remove(card)
            say(RemoteBoard.commentMessage(status: r.status, data: r.data), card: card)
            // A read dropped above may have held the history: read the latest 50 again, now with this comment in them.
            if r.status == 200 { await loadComments(card) }
        }
    }

    // MARK: Answering, as on the Mac

    /// Starts the 5 seconds: the Mac's `answerProblem` first, then the outbox. Nothing leaves the iPad before they are over.
    /// The answer belongs to the pairing it was given on and is posted to that one only.
    func answer(_ text: String, typed: Bool, to decision: RemoteSnapshot.Decision) {
        guard let agent = agent() else { answerNotes[decision.card] = "This answer was not sent. Couldn't reach your Mac."; return }
        if let problem = answers.add(text, typed: typed, to: decision, now: Date()) { answerNotes[decision.card] = problem; return }
        if typed { answerDrafts[decision.card] = nil }
        answerNotes[decision.card] = nil
        givenBack.remove(decision.card)
        let card = decision.card
        Task {
            while let item = answers.pending(card), !item.sending {
                let left = item.sendAt.timeIntervalSinceNow
                if left > 0 { try? await Task.sleep(for: .seconds(left)); continue }
                if let due = answers.begin(card, now: Date()) { await post(due, on: agent) }
            }
        }
    }

    /// Takes the answer back while it waits, and puts typed text back in the field.
    func undo(_ card: String) {
        guard let item = answers.undo(card) else { return }
        if item.typed { answerDrafts[card] = item.text }
    }

    /// The app left the front, or the pairing went: what has not been handed over yet is taken back, since it may not run
    /// again for a while or would go to another Mac.
    func leaving(_ why: String = "This answer was not sent, because Cherry Flow left the screen before the 5 seconds were over.") {
        for item in answers.takeBackAll() {
            giveBack(item, why)
        }
    }

    /// The one place the iPad answers: the Mac's `CherryWriter().comment`, sent once, to the pairing the answer was given on,
    /// and only after a fresh snapshot shows that its question is still the one open.
    private func post(_ item: PendingAnswer, on queued: RemoteAgent) async {
        guard let current = agent(), current.isSame(as: queued) else {
            answers.finished(item.id, sent: false, window: nil)
            giveBack(item, "This answer was not sent, because this iPad was disconnected or paired again.")
            return
        }
        let mine = snapshotReads.start()
        let read = await Self.send(queued, RemoteSnapshot.request)
        guard read.status == 200, let fresh = try? RemoteSnapshot(data: read.data) else {
            answers.finished(item.id, sent: false, window: nil)
            giveBack(item, "This answer was not sent. Your Mac could not show whether the question is still open.")
            return
        }
        // The send-time read decides; a newer read already shown can only add a refusal.
        let newest = snapshotReads.take(mine)
        let cached = snapshot
        if newest { show(fresh) }
        if let problem = answers.sendProblem(item, fresh: fresh, freshIsNewest: newest, cached: cached) {
            answers.finished(item.id, sent: false, window: nil)
            giveBack(item, "This answer was not sent. \(problem)")
            await refresh()
            return
        }
        let window = fresh.decisions.first { $0.card == item.id }?.answerWindow
        guard let request = RemoteSnapshot.answerRequest(card: item.id, text: item.text) else {
            answers.finished(item.id, sent: false, window: nil)
            return
        }
        let r = await Self.send(queued, request)
        // After a 200 this question takes no second answer, whether or not the refresh below works.
        answers.finished(item.id, sent: r.status == 200, window: window)
        let message = RemoteSnapshot.answerMessage(status: r.status, data: r.data)
        if r.status == 200 {
            answerNotes[item.id] = message
            givenBack.remove(item.id)
            await refresh()
        } else {
            giveBack(item, message)
        }
    }

    private func giveBack(_ item: PendingAnswer, _ why: String) {
        guard decisions.contains(where: { $0.card == item.id }) else {
            // Its row is gone already: keep the text and the reason where they can still be read.
            returned.append(ReturnedAnswer(card: item.id, title: item.title, question: item.ask.text, text: item.text, why: why))
            return
        }
        if item.typed, (answerDrafts[item.id] ?? "").isEmpty { answerDrafts[item.id] = item.text }
        answerNotes[item.id] = why
        givenBack.insert(item.id)
    }

    // MARK: Cards for decisions

    /// The card behind a decision: from the board, or read by id when the board does not have it (its read failed).
    func card(for decision: RemoteSnapshot.Decision) async -> RemoteCard? {
        if let card = board?.card(decision.card) { return card }
        guard let agent = agent() else { return nil }
        let r = await Self.send(agent, RemoteBoard.cardRequest(card: decision.card))
        guard r.status == 200 else { return nil }
        return try? RemoteBoard.card(reply: r.data, topic: snapshot?.card(decision.card)?.topic)
    }

    // MARK: Feature ideas

    /// POST remote/feature-ideas. Returns what to say and whether it was sent.
    func sendIdea(project: String?, title: String, idea: String) async -> (sent: Bool, message: String) {
        // One at a time: the Mac keeps every idea it gets, so a second tap would make a second draft.
        guard !ideaSending else { return (false, "An idea is already on its way. Wait for your Mac's answer.") }
        if let problem = RemoteSnapshot.ideaProblem(title: title, idea: idea) { return (false, problem) }
        guard let agent = agent() else { return (false, "Not sent. Couldn't reach your Mac.") }
        ideaSending = true
        defer { ideaSending = false }
        let r = await Self.send(agent, RemoteSnapshot.ideaRequest(project: project, title: title, idea: idea))
        return (r.status == 200, RemoteSnapshot.ideaMessage(status: r.status, data: r.data))
    }

    private func say(_ text: String, card: String) {
        notices[card] = text
        notice = text
        noticeTask?.cancel()
        noticeTask = Task { try? await Task.sleep(for: .seconds(4)); if !Task.isCancelled { notice = nil } }
    }

    /// The agent's answer, or no status when it did not come within `timeout`.
    private static func send(_ agent: RemoteAgent, _ request: AgentRequest) async -> (status: Int?, data: Data) {
        await withTaskGroup(of: (status: Int?, data: Data)?.self) { group in
            group.addTask { await agent.send(request) }
            group.addTask { try? await Task.sleep(for: timeout); return nil }
            let first = (await group.next()) ?? nil
            group.cancelAll()
            return first ?? (nil, Data())
        }
    }
}

/// An answer that came back after its question left the list.
struct ReturnedAnswer: Identifiable {
    let id = UUID()
    let card: String
    let title: String
    let question: String
    let text: String
    let why: String
}
