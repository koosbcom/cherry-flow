import Foundation

// CF-607: a production rollout card that asks "approve single PR" shows on Decisions and on the card panel as one
// question in the app's language, with a button that opens the deliverable's Approve single PR panel. The approval
// itself stays on that panel, with the SHAs; nothing here sends an answer.

/// What Decisions and the card panel show for an `approve single PR` ask whose note and deliverable were found.
public struct SinglePRApprovalAsk: Equatable, Sendable {
    public struct PR: Equatable, Sendable {
        /// `owner/repo#12`.
        public var label: String
        public var url: URL?
        public init(label: String, url: URL?) { self.label = label; self.url = url }
    }

    /// The deliverable whose panel approves it.
    public var deliverable: String
    public var question: String
    public var prs: [PR]
    /// One line per repo, as the rollout panel shows them (`owner/repo: green`).
    public var checks: [SinglePRRolloutLine]
    /// Why it cannot be approved yet, one sentence each. Empty when it can.
    public var blockers: [String]

    public var canApprove: Bool { blockers.isEmpty }
}

/// True for the dispatcher's `approve single PR` ask, and not for `single PR changed` or `single PR conflict`.
public func isApproveSinglePRAsk(_ text: String) -> Bool {
    let first = text.trimmingCharacters(in: .whitespacesAndNewlines).split(whereSeparator: \.isNewline).first.map { $0.lowercased() } ?? ""
    return first.contains("approve single pr") && !first.contains("single pr changed")
}

/// The single PR approval a card's ask stands for, or nil when the ask is something else, the deliverable whose prod
/// stage waits on this card is not found, or the card holds no readable rollout note for this ask (AC4).
/// `comments` is read only once the ask and the deliverable match, so callers may pass something costly.
public func singlePRApprovalAsk(card: String, ask: TrelloComment?, deliverables: [Deliverable], comments: () -> [TrelloComment]) -> SinglePRApprovalAsk? {
    guard let ask, isApproveSinglePRAsk(ask.text),
          let d = deliverables.first(where: { singlePRRolloutStage(for: $0)?.card == card }) else { return nil }
    // The state is the one the deliverable's Approve single PR panel reads, from the whole history, so both screens agree.
    let all = comments()
    guard let pending = pendingRollout(comments: all), pending.ask.at == ask.at, pending.ask.text == ask.text else { return nil }
    // This ask's note is the newest `Single PR:` note, from anyone, after the previous `approve single PR` ask and
    // before this one. Only that one counts, never an older one: it must be whole and name exactly the PRs and heads
    // the panel approves.
    let previous = all.filter { c in latestAsk([c]).map { isApproveSinglePRAsk($0.text) } == true && c.at < ask.at }.map(\.at).max()
    let window = all.filter { c in (previous.map { c.at > $0 } ?? true) && c.at < ask.at }
    guard let note = window.filter({ singlePRNote($0.text) != nil }).max(by: { $0.at < $1.at }),
          let parsed = singlePRNote(note.text), !parsed.prs.isEmpty, parsed.invalid.isEmpty, parsed.prs.allSatisfy({ $0.number > 0 }),
          Set(parsed.prs.map(pairKey)) == Set(pending.choice.prs.map(pairKey)) else { return nil }
    let choice = pending.choice
    guard !choice.prs.isEmpty, choice.invalid.isEmpty, choice.prs.allSatisfy({ $0.number > 0 }) else { return nil }

    let prs = choice.prs.map { SinglePRApprovalAsk.PR(label: "\($0.repo)#\($0.number)", url: choice.link(for: $0)) }
    let names = prs.map(\.label).joined(separator: ", ")
    let question = prs.count == 1
        ? coreText("Approve: merge %@ into its base branch, then deploy to production", table: "Decisions", names)
        : coreText("Approve: merge %@ into their base branches, then deploy to production", table: "Decisions", names)

    var blockers: [String] = []
    for line in choice.conflicts {
        blockers.append(coreText("It cannot be approved yet: the PR conflicts with its base branch (%@).", table: "Decisions", line.value))
    }
    for line in choice.checks where line.isProblem {
        blockers.append(coreText("It cannot be approved yet: the checks on %@ are not green.", table: "Decisions", repoOf(line.value)))
    }
    for line in choice.reviews where line.isProblem {
        blockers.append(coreText("It cannot be approved yet: changes were requested on %@.", table: "Decisions", repoOf(line.value, separator: " ")))
    }
    if !choice.canApprove, blockers.isEmpty {
        blockers.append(coreText("It cannot be approved yet. The deliverable shows why.", table: "Decisions"))
    }
    // One line per repo; a repo the note gave no Checks line for says so, without changing the approval rule.
    let label = coreText("Checks", table: "Decisions")
    var checks = choice.checks
    for repo in choice.prs.map(\.repo) where !checks.contains(where: { repoOf($0.value) == repo }) {
        checks.append(SinglePRRolloutLine(label: label, value: coreText("%@: not reported", table: "Decisions", repo), isProblem: true))
    }
    return SinglePRApprovalAsk(deliverable: d.id, question: question, prs: prs, checks: checks, blockers: blockers)
}

/// The `Single PR:` lines of a comment that is not an ask, also one the dispatcher posted under its own signature.
private func singlePRNote(_ text: String) -> SinglePRAsk? {
    guard latestAsk([TrelloComment(at: .distantPast, text: text)]) == nil else { return nil }
    let signed = text.hasPrefix("Dispatcher | ") ? String(text.dropFirst("Dispatcher | ".count)) : text
    return parseSinglePRAsk(signed)
}

private func pairKey(_ pr: SinglePRRef) -> String { "\(pr.repo.lowercased())#\(pr.number)@\(pr.sha.lowercased())" }

/// `owner/repo: red` -> `owner/repo`.
private func repoOf(_ value: String, separator: String = ": ") -> String {
    value.components(separatedBy: separator).first ?? value
}

/// The decision as the screen shows it for an `approve single PR` ask: the question in the app's language and no
/// options, reply or recommendation, since the approval happens on the deliverable. Unchanged otherwise.
public func withSinglePRApproval(_ d: Decision, deliverables: [Deliverable], comments: () -> [TrelloComment]) -> Decision {
    guard let card = d.card?.id, let approval = singlePRApprovalAsk(card: card, ask: d.ask, deliverables: deliverables, comments: comments) else { return d }
    var out = d
    out.question = approval.question
    out.reason = ""
    out.recommended = nil
    out.alternatives = []
    out.singlePR = approval
    return out
}

/// The project filter that shows this deliverable: the one selected, unless it would hide the deliverable.
public func projectShowing(_ d: Deliverable, selected: String?) -> String? {
    selected == nil || selected == d.project ? selected : d.project
}

/// "Open the card" names Trello only on a Trello board; on Cherry Flow's own board it says to read the card (AC5).
public func onBoard(_ d: Decision, trello: Bool) -> Decision {
    guard !trello else { return d }
    let key = DecisionOption.openCard.key
    var out = d
    func fix(_ o: DecisionOption) -> DecisionOption {
        guard o.action == .openCard, o.key == key else { return o }
        var o = o
        o.detail = coreText("Read everything on the card.", table: "Decisions")
        return o
    }
    out.recommended = d.recommended.map(fix)
    out.alternatives = d.alternatives.map(fix)
    return out
}
