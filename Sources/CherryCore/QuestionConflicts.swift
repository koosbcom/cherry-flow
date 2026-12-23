import Foundation

// Approvals are checked for merge conflicts before they reach the user (ConflictGate.swift), but a question on a card with
// a pull request was not: "The builder failed. Try again?" could wait on a conflict nobody told the builder about, and the
// answer "Retry from where you stopped." did not name it either. Here every such question is checked first. A conflict goes
// to the builder once per PR and head, as the answer to the open question, because that is the only thing the dispatcher
// reads while it waits. If the conflict is still there when the card asks again, the user sees the question with the
// conflicting files, and whatever they answer carries the conflict to the builder.

/// How often the PR behind an open question is read again, so a base that moves on is noticed while the question waits.
let questionCheckInterval: TimeInterval = 120

/// How long a question may be held back unchecked. After that it shows as it is: GitHub being unreachable, or the app being
/// closed while the iPad is in use, must not hide a question for good.
public let questionCheckGrace: TimeInterval = 10 * 60

/// What the last look at the PR behind an open question found.
public struct QuestionCheck: Codable, Equatable, Sendable {
    public var pr: URL
    public var ask: TrelloComment
    public var at: Date
    /// The PR as read when it conflicted; nil when it did not.
    public var conflict: PRMergeState?
    /// The conflicting files, once the builder was told and the conflict is still there.
    public var help: ConflictHelpState?
    public var board: String?

    public init(pr: URL, ask: TrelloComment, at: Date, conflict: PRMergeState? = nil, help: ConflictHelpState? = nil, board: String? = nil) {
        self.pr = pr; self.ask = ask; self.at = at; self.conflict = conflict; self.help = help; self.board = board
    }

    func matches(pr: URL, ask: TrelloComment, board: String?) -> Bool {
        if let board, !sendBackEntryHere(self.board, current: board) { return false }
        return samePR(self.pr, pr) && sameQuestion(self.ask, ask)
    }
}

private func sameQuestion(_ a: TrelloComment, _ b: TrelloComment) -> Bool {
    if let x = a.id, let y = b.id { return x == y }
    return a == b
}

/// The PR to check before this question is shown, or nil when an answer could not take a conflict to the builder: a merge,
/// stage or pins question, a failed start, a special review, or a card without a builder or a PR.
func questionPR(_ d: Decision, state: CardState?) -> URL? {
    guard d.kind != .merge, d.ask != nil, let state, state.phase == .asking, !state.scopedReview,
          ["building", "ci"].contains(state.resumeTo), !(state.builder ?? "").isEmpty else { return nil }
    return state.pr
}

public struct QuestionConflictJob: Equatable, Sendable {
    public var card: String
    public var title: String
    public var pr: URL
    public var ask: TrelloComment
    public var repo: String?
}

/// The open questions whose PR should be read now. One that was already answered is left to the dispatcher.
public func questionConflictJobs(decisions: [Decision], cards: [String: CardState], ledger: SendBackLedger, busy: Set<String> = [],
                                 now: Date, board: String? = nil) -> [QuestionConflictJob] {
    decisions.compactMap { d in
        guard let card = d.card, let ask = d.ask, case .yes = d.answer, !busy.contains(card.id),
              let pr = questionPR(d, state: cards[card.id]) else { return nil }
        if let c = ledger.questionChecks[card.id], c.matches(pr: pr, ask: ask, board: board), now.timeIntervalSince(c.at) < questionCheckInterval { return nil }
        return QuestionConflictJob(card: card.id, title: card.title, pr: pr, ask: ask, repo: cards[card.id]?.repo ?? card.repo)
    }
}

/// The questions as shown. One that is not checked yet is left out (`withPendingApprovals` shows it as being checked), and
/// one whose PR still conflicts says so and offers to give the conflict to the builder.
public func questionCheckedDecisions(_ items: [Decision], cards: [String: CardState], ledger: SendBackLedger, now: Date, board: String? = nil) -> [Decision] {
    items.compactMap { d in
        guard let card = d.card, let ask = d.ask, let pr = questionPR(d, state: cards[card.id]) else { return d }
        guard let c = ledger.questionChecks[card.id], c.matches(pr: pr, ask: ask, board: board) else {
            return now.timeIntervalSince(ask.at) < questionCheckGrace ? nil : d
        }
        return c.conflict.map { conflictQuestion(d, pr: pr, current: $0, help: c.help) } ?? d
    }
}

private func conflictQuestion(_ d: Decision, pr: URL, current: PRMergeState, help: ConflictHelpState?) -> Decision {
    var out = d
    let resolve = keyed {
        DecisionOption(label: coreText("Ask the builder to resolve the conflict", table: "SendBack"),
                       detail: coreText("It gets the conflict and the steps to resolve it, then continues the card.", table: "SendBack"),
                       action: .copyAndOpen(conflictAnswer(pr: pr, current: current)))
    }
    if [.retryAgent, .checkAgain].contains(d.kind) {
        // Trying again without the conflict is what failed, so that option goes.
        out.question = coreText("The pull request has merge conflicts. Ask the builder to resolve them?", table: "SendBack")
    } else if let r = d.recommended {
        out.alternatives.insert(r, at: 0)
    }
    out.recommended = resolve
    out.lowRisk = false // never answered together with other cards: the text names this PR
    out.reason = [help?.helpText, d.reason].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n\n")
    return out
}

public enum QuestionConflictOutcome: Equatable, Sendable {
    /// The question can be shown, with the conflict when there is one.
    case checked(QuestionCheck)
    /// The builder was given the conflict, for this head.
    case sent(QuestionCheck, head: String)
    /// Nothing is known yet: look again after this long.
    case retry(TimeInterval)
}

/// Reads the PR behind an open question. A new conflict is sent to the builder as the answer; one it was already given on
/// this head goes to the user, with the files.
public func checkQuestionConflict(
    _ job: QuestionConflictJob, sentMarker: String?, previous: QuestionCheck?, now: Date, board: String?,
    readPR: @Sendable () async -> Result<PRMergeState, SendBackProblem>,
    answer: @Sendable (_ text: String) async -> SendBackProblem?,
    inspectConflicts: @Sendable (_ current: PRMergeState) async -> [ConflictSideSummary]
) async -> QuestionConflictOutcome {
    guard case .success(let current) = await readPR() else { return .retry(60) }
    var check = QuestionCheck(pr: job.pr, ask: job.ask, at: now, board: board)
    guard current.state == "OPEN" else { return .checked(check) }
    guard current.conflicts else {
        return current.mergeable == "MERGEABLE" && current.mergeStateStatus != "UNKNOWN" ? .checked(check) : .retry(15)
    }
    check.conflict = current
    if !conflictAlreadySent(sentMarker, pr: job.pr, head: current.headRefOid) {
        return await answer(conflictAnswer(pr: job.pr, current: current)) == nil ? .sent(check, head: current.headRefOid) : .retry(60)
    }
    if let p = previous, p.matches(pr: job.pr, ask: job.ask, board: board), p.conflict == current, let help = p.help, !help.conflicts.isEmpty {
        check.help = help
        return .checked(check)
    }
    let files = await inspectConflicts(current)
    let reason = "The builder was asked to resolve this conflict and pushed nothing new since."
    check.help = ConflictHelpState(pr: job.pr, baseBranch: current.baseBranch, head: current.headRefOid, ask: job.ask, reason: reason, conflicts: files,
                                   helpText: conflictHelpRequest(pr: job.pr, baseBranch: current.baseBranch, reason: reason, conflicts: files), board: board)
    return .checked(check)
}

/// The text to send for an answer on a card whose PR conflicts. A bare retry becomes the conflict itself, and anything else
/// keeps the user's words first, so the builder hears about the conflict whatever the answer is.
public func answerWithConflict(_ text: String, ask: TrelloComment, check: QuestionCheck?) -> String {
    guard let check, let current = check.conflict, sameQuestion(check.ask, ask), !carriesConflict(text) else { return text }
    let conflict = conflictAnswer(pr: check.pr, current: current)
    let said = text.trimmingCharacters(in: .whitespacesAndNewlines)
    let bare = (retryAnswers + ["go", "retry from where you stopped.", "retry the checks."]).contains(said.lowercased())
    return bare ? conflict : said + "\n\n" + conflict
}

/// Whether an answer already carries a conflict to the builder.
public func carriesConflict(_ text: String) -> Bool { text.contains(conflictOpening) }

// The texts below go to the card and to the builder, which read English whatever the app's language. A builder that starts
// over sees only the first 700 characters of an answer, so the steps come first. It must not start with "retry" (such
// answers are left out there) or like a signed comment, and must not name findings, which the dispatcher would look for.

private let conflictOpening = "Resolve the merge conflict first:"

/// What a builder that stopped halfway must look for: a resolution it committed and never pushed.
let unpushedWorkFirst = "Look in your worktree first: if the conflict is already resolved in commits that were not pushed, validate and push them instead of starting over."

func conflictAnswer(pr: URL, current: PRMergeState) -> String {
    let base = current.baseBranch
    return [
        "\(conflictOpening) \(pr.absoluteString) (head \(current.headRefOid.prefix(7))) conflicts with \(base).",
        unpushedWorkFirst,
        "Otherwise run git fetch origin \(base), merge origin/\(base) into the PR branch and resolve every conflict, keeping what both sides intended. Run the repo's lint and tests, push to the same branch without force, and confirm that GitHub reports the pushed head as MERGEABLE.",
        "Then continue the card. If a question or review finding is still open, handle it or ask again.",
        "(Cherry Flow wrote this part from the state of the pull request.)",
    ].joined(separator: "\n")
}
