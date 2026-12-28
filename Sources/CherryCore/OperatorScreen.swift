import Foundation

// CF-644: the Operator screen on the Mac. It reads `runs.jsonl` (CF-639) through `operatorHistory` and `operatorShare`
// (CF-640) and the dispatcher's state for 'Change this'. Mac only: nothing here is served to a paired iPad.

/// Whether 'Change this' can reach the card's builder now.
public enum OperatorChangeThis: Equatable, Sendable {
    case available
    /// Why the dispatcher would not read an override now; the screen shows it and keeps the button off.
    case unavailable(String)
}

/// One Operator run as the screen shows it.
public struct OperatorScreenRow: Equatable, Identifiable, Sendable {
    /// The run's id in `runs.jsonl`.
    public var id: String
    /// The card id the run names (`CF-…`).
    public var card: String
    /// The dispatcher's key for that card, where an override is posted. The run's own id when the dispatcher has none.
    public var target: String
    public var project: String
    public var at: Date
    public var question: String
    public var outcome: OperatorOutcome
    /// The outcome in the app's language.
    public var result: String
    public var reason: String?
    public var evidence: [String]
    /// "Answer" for an answered run, "Recommendation" for one brought to the owner, nil when the run has neither.
    public var replyTitle: String?
    public var reply: String?
    /// The options an escalation offered the owner.
    public var options: [String]
    public var changeThis: OperatorChangeThis
}

/// What the Operator screen shows.
public struct OperatorScreenModel: Equatable, Sendable {
    /// The 14-day share: "Resolved in 14 days: 7 of 9 (78%)", or "No questions in 14 days".
    public var header: String
    public var share: OperatorShare
    /// The last 90 days, newest first.
    public var rows: [OperatorScreenRow]
}

/// The outcome as the screen says it.
public func operatorResultText(_ outcome: OperatorOutcome) -> String {
    switch outcome {
    case .answered: coreText("Answered", table: "Operator")
    case .escalated: coreText("Brought to you", table: "Operator")
    case .timedOut: coreText("Timed out", table: "Operator")
    case .failed: coreText("Failed", table: "Operator")
    }
}

/// The header for a 14-day share.
public func operatorShareHeader(_ share: OperatorShare) -> String {
    guard let percent = share.percent else { return coreText("No questions in 14 days", table: "Operator") }
    return coreText("Resolved in 14 days: %lld of %lld (%lld%%)", table: "Operator", share.answered, share.received, Int(percent.rounded()))
}

/// The dispatcher's key for a run's card: the card id itself, else the card whose short link is that id.
func operatorTarget(_ card: String, dispatcher: DispatcherData) -> String? {
    if dispatcher.cards[card] != nil { return card }
    return dispatcher.cards.filter { $0.value.shortLink == card }.keys.sorted().first
}

/// The screen for these runs at `now`. `dispatcher` is nil when its files could not be read; 'Change this' is then off.
public func operatorScreen(runs: [OperatorRun], dispatcher: DispatcherData?, now: Date) -> OperatorScreenModel {
    let share = operatorShare(runs, now: now)
    let rows = operatorHistory(runs, now: now).map { run -> OperatorScreenRow in
        let target = dispatcher.flatMap { operatorTarget(run.card, dispatcher: $0) } ?? run.card
        let change: OperatorChangeThis
        if let dispatcher {
            change = overrideProblem(card: target, dispatcher: dispatcher).map(OperatorChangeThis.unavailable) ?? .available
        } else {
            change = .unavailable(coreText("The dispatcher's files could not be read.", table: "Operator"))
        }
        let replyTitle: String?, reply: String?
        if let answer = run.answer, !answer.isEmpty {
            (replyTitle, reply) = (coreText("Answer", table: "Operator"), answer)
        } else if let recommendation = run.recommendation, !recommendation.isEmpty {
            (replyTitle, reply) = (coreText("Recommendation", table: "Operator"), recommendation)
        } else {
            (replyTitle, reply) = (nil, nil)
        }
        return OperatorScreenRow(id: run.id, card: run.card, target: target, project: run.project, at: run.at,
                                 question: run.question, outcome: run.outcome, result: operatorResultText(run.outcome),
                                 reason: run.reason, evidence: run.evidence, replyTitle: replyTitle, reply: reply,
                                 options: run.options, changeThis: change)
    }
    return OperatorScreenModel(header: operatorShareHeader(share), share: share, rows: rows)
}

/// The most a card comment holds.
private let commentLimit = 16_384

/// Why this correction can't go to the builder as typed, or nil.
public func operatorChangeProblem(_ text: String) -> String? {
    let said = overrideBody(text)
    if said.isEmpty { return coreText("Write what the builder should change.", table: "Operator") }
    if looksSigned(operatorOverride(text)) { return coreText("The dispatcher would take this for a message from an agent, because it starts with a few words and a bar ( | ). Write it without the bar.", table: "Operator") }
    if operatorOverride(said).utf16.count > commentLimit { return coreText("A comment holds at most 16,384 characters.", table: "Operator") }
    return nil
}

/// The comment 'Change this' posts: `override: <text>`. A text the user already began with `override:` is not doubled.
public func operatorOverride(_ text: String) -> String { "override: " + overrideBody(text) }

/// The typed text without spaces around it or a leading `override:`.
private func overrideBody(_ text: String) -> String {
    let said = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard said.lowercased().hasPrefix("override:") else { return said }
    return String(said.dropFirst("override:".count)).trimmingCharacters(in: .whitespacesAndNewlines)
}

/// What 'Change this' sends for a row, or why it can't: the row's own reason first, then the text's.
public func operatorChange(_ row: OperatorScreenRow, text: String) -> Result<String, OperatorChangeRefusal> {
    if case .unavailable(let why) = row.changeThis { return .failure(OperatorChangeRefusal(reason: why)) }
    if let why = operatorChangeProblem(text) { return .failure(OperatorChangeRefusal(reason: why)) }
    return .success(operatorOverride(text))
}

/// Why 'Change this' sent nothing.
public struct OperatorChangeRefusal: Error, Equatable, Sendable {
    public var reason: String
}
