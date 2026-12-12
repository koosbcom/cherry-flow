import Foundation

// Step 8, Part D (R160–R165): the vault events, worked out from what Cherry Flow already reads (the board, the dispatcher's
// state and phase log) and from his own actions in the app. A small record of what was seen keeps every event to once; the
// first look only takes a baseline, so the history before step 8 is not written card by card.

/// One card as the vault needs it.
public struct VaultCardInput: Sendable {
    public var id, project, title: String
    public var feature, repo, pr: String?
    public var phase: Phase?
    public var list: ListKind?
    public var created, started, done: Date?
    public var head: String?
    public var ledger: [LedgerFinding]
    /// This card's phase changes, oldest first.
    public var events: [PhaseEvent]
    /// The language of the card's feature (`featureLanguage`), for a card note written for the first time.
    public var language: OutputLanguage?
    public init(id: String, project: String, title: String, feature: String?, repo: String?, pr: String?, phase: Phase?, list: ListKind?,
                created: Date?, started: Date?, done: Date?, head: String?, ledger: [LedgerFinding], events: [PhaseEvent], language: OutputLanguage? = nil) {
        self.id = id; self.project = project; self.title = title; self.feature = feature; self.repo = repo; self.pr = pr; self.phase = phase
        self.list = list; self.created = created; self.started = started; self.done = done; self.head = head; self.ledger = ledger; self.events = events
        self.language = language
    }
}

/// What has been written already, kept with the journal.
public struct VaultWatch: Codable, Equatable, Sendable {
    public struct Seen: Codable, Equatable, Sendable {
        public var rounds: [VaultReviewLine] = []
        public var done = false
        public var discarded = false
        public var decisions: [String] = []
    }
    public var started = false
    public var cards: [String: Seen] = [:]
    /// Last cards done per project, newest first, at most 20.
    public var doneByProject: [String: [String]] = [:]
    /// Cards whose digest the app should ask the helper for.
    public var digests: [String] = []
    public init() {}
}

/// PASS or FAIL for each finished review, in order: the phase a card goes to when it leaves `verifying`.
public func reviewVerdicts(card: String, events: [PhaseEvent]) -> [String] {
    let mine = events.filter { $0.card == card }
    var out: [String] = []
    for (a, b) in zip(mine, mine.dropFirst()) where a.to == .verifying && b.to != .verifying {
        out.append([.approval, .done, .waiting].contains(b.to) ? "PASS" : "FAIL")
    }
    return out
}

private func facts(_ c: VaultCardInput, rounds: [VaultReviewLine], decisions: [String], discarded: Bool) -> VaultCardFacts {
    let phase = c.list == .done ? "done" : c.list == .discarded ? "discarded" : c.phase.map { "\($0)" } ?? c.list?.rawValue ?? "to do"
    return VaultCardFacts(id: c.id, project: c.project, title: c.title, feature: c.feature, repo: c.repo, pr: c.pr, phase: phase,
                          created: c.created, started: c.started, done: c.done, reviews: rounds, decisions: decisions, discarded: discarded,
                          language: c.language)
}

/// New events since the last look, oldest first. Updates `watch`.
public func vaultEvents(_ watch: inout VaultWatch, cards: [VaultCardInput], now: Date) -> [VaultEvent] {
    var out: [VaultEvent] = []
    let first = !watch.started
    watch.started = true
    for c in cards {
        var seen = watch.cards[c.id] ?? VaultWatch.Seen()
        let verdicts = reviewVerdicts(card: c.id, events: c.events)
        let isDone = c.list == .done || c.phase == .done, isDiscarded = c.list == .discarded
        if first {
            // Baseline: what is there now counts as written.
            seen.rounds = verdicts.enumerated().map { VaultReviewLine(round: $0.offset + 1, head: "", verdict: $0.element, open: [], fixed: [], new: []) }
            seen.done = isDone; seen.discarded = isDiscarded
            watch.cards[c.id] = seen
            continue
        }
        for (i, verdict) in verdicts.enumerated() where i >= seen.rounds.count {
            let r = i + 1
            seen.rounds.append(VaultReviewLine(round: r, head: c.head ?? "", verdict: verdict,
                                               open: c.ledger.filter(\.isOpen).map(\.id), fixed: c.ledger.filter { $0.status == "fixed" }.map(\.id),
                                               new: c.ledger.filter { $0.round == r }.map(\.id)))
            out.append(VaultEvent(id: "\(c.id)/review/\(r)", project: c.project, message: "\(c.id): review round \(r) \(verdict)",
                                  changes: [.card(facts(c, rounds: seen.rounds, decisions: seen.decisions, discarded: false))], at: now))
        }
        if isDone, !seen.done {
            seen.done = true
            var list = [c.id] + (watch.doneByProject[c.project] ?? []).filter { $0 != c.id }
            list = Array(list.prefix(20)); watch.doneByProject[c.project] = list
            var changes: [VaultChange] = [.card(facts(c, rounds: seen.rounds, decisions: seen.decisions, discarded: false)), .index(features: [], done: list)]
            let mine = c.events.filter { $0.card == c.id }
            if mine.count >= 2, mine[mine.count - 2].to == .approval, mine.last?.to == .done {
                changes.append(.log(line: decisionLine(at: mine.last!.at, card: c.id, what: "merged by Sergio", text: c.pr ?? "", id: "\(c.id)/merged"), id: "\(c.id)/merged"))
            }
            out.append(VaultEvent(id: "\(c.id)/done", project: c.project, message: "\(c.id): done", changes: changes, at: now))
            if !watch.digests.contains(c.id) { watch.digests.append(c.id) }
        }
        if isDiscarded, !seen.discarded {
            seen.discarded = true
            out.append(VaultEvent(id: "\(c.id)/discarded", project: c.project, message: "\(c.id): discarded",
                                  changes: [.card(facts(c, rounds: seen.rounds, decisions: seen.decisions, discarded: true))], at: now))
        }
        watch.cards[c.id] = seen
    }
    return out
}

extension VaultEvent {
    /// The index block needs the project's features too: the app fills them in before writing.
    public func withIndexFeatures(_ features: [VaultIndexFeature], done: [String]?) -> VaultEvent {
        var e = self
        e.changes = changes.map { if case .index(_, let d) = $0 { return .index(features: features, done: done ?? d) }; return $0 }
        return e
    }
}

/// The feature's note, from its deliverable.
public func featureFacts(_ d: Deliverable, cards: [String], estimate: String? = nil) -> VaultFeatureFacts {
    VaultFeatureFacts(id: d.id, project: d.project, name: d.feature, promise: d.promise, scenarios: d.scenarios.map { "\($0.id) \($0.text)" },
                      outOfScope: d.outOfScope, estimate: estimate,
                      stages: (d.history + d.stages).map { s in
                          VaultStageLine(kind: s.round > 1 ? "\(s.kind.rawValue) (round \(s.round))" : s.kind.rawValue,
                                         status: s.decided?.rawValue ?? (s.card == nil ? "waiting" : "planned"),
                                         pins: s.pins, link: s.link, at: s.at, reason: s.reason)
                      },
                      cards: cards, language: d.outputLanguage)
}

/// R162: the feature's note, a note per card, the index.
public func featureCreatedEvent(_ d: Deliverable, cards: [(id: String, title: String, repo: String)], index: [VaultIndexFeature], at: Date) -> VaultEvent {
    var changes: [VaultChange] = [.feature(featureFacts(d, cards: cards.map(\.id)))]
    changes += cards.map { c in
        .card(VaultCardFacts(id: c.id, project: d.project, title: c.title, feature: d.feature, repo: c.repo, pr: nil, phase: "to do",
                             created: at, started: nil, done: nil, reviews: [], decisions: [], discarded: false, language: d.outputLanguage))
    }
    changes.append(.index(features: index, done: []))
    return VaultEvent(id: "feature/\(d.id)/created", project: d.project, message: "\(d.feature): feature created", changes: changes, at: at)
}

/// R163: his answer to a decision, once it is sent. `seq` counts his answers on the card.
public func answerEvent(project: String, card: String, option: String?, text: String, at: Date, seq: Int) -> VaultEvent {
    let id = "\(card)/answer/\(seq)"
    let what = option.map { "answered: \($0)" } ?? "answered"
    return VaultEvent(id: id, project: project, message: "\(card): answered",
                      changes: [.log(line: decisionLine(at: at, card: card, what: what, text: text, id: id), id: id)], at: at)
}

/// R163: a stage approved or rejected, with the feature's note brought up to date by the caller's next feature event.
public func stageEvent(_ d: Deliverable, kind: StageKind, approved: Bool, text: String, round: Int, at: Date, cards: [String] = []) -> VaultEvent {
    let verb = approved ? "approved" : "rejected", id = "stage/\(d.id)/\(kind.rawValue)/\(round)/\(verb)"
    let line = decisionLine(at: at, card: d.feature, what: "\(kind.rawValue) \(verb)", text: text, id: id)
    return VaultEvent(id: id, project: d.project, message: "\(d.feature): \(kind.rawValue) \(verb)",
                      changes: [.log(line: line, id: id), .feature(featureFacts(d, cards: cards))], at: at)
}

/// R163: he locked a feature's deliverable.
public func lockEvent(project: String, feature: String, draft: String, at: Date) -> VaultEvent {
    let id = "lock/\(draft)"
    return VaultEvent(id: id, project: project, message: "\(feature): deliverable locked",
                      changes: [.log(line: decisionLine(at: at, card: feature, what: "deliverable locked", text: "", id: id), id: id)], at: at)
}

// MARK: Digest (R165)

/// The helper's only message: Haiku at low effort, from the card's facts and text. `language` is the card's feature's
/// (`featureLanguage`); for English the prompt is the same bytes as before.
public func digestPrompt(facts f: VaultCardFacts, cardText: String, language: OutputLanguage = .en) -> String {
    """
    Write the digest of a finished task for Sergio's project notes, in at most 120 words of plain \(language.promptName): what changed, what was decided and why, and what to remember next time (a trap, a rule, a follow-up). No headings, no lists, no praise. Use only what is below; if something is not there, leave it out.

    Task: \(f.id) \(f.title) · repo \(f.repo ?? "none") · feature \(f.feature ?? "none")
    Review log:
    \(f.reviews.isEmpty ? "none" : f.reviews.map(\.line).joined(separator: "\n"))
    Decisions:
    \(f.decisions.isEmpty ? "none" : f.decisions.joined(separator: "\n"))

    === Task text ===
    \(cardText.prefix(6_000))
    === End of task text ===
    """
}

/// The reply as one paragraph of at most 120 words.
public func digestText(_ reply: String) -> String {
    let words = reply.split(whereSeparator: \.isWhitespace)
    return words.prefix(120).joined(separator: " ")
}
