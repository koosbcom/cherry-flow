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

/// The cards of the board that is open now, by the dispatcher's key (or short link), with their project. A run's card
/// number only means the same card on the board the run came from, so 'Change this' needs the card here, in the run's
/// project.
public struct OperatorBoard: Equatable, Sendable {
    public var projects: [String: String]
    public init(projects: [String: String]) { self.projects = projects }
}

/// Whether the runs file speaks for this dispatcher folder. Only the standard dispatcher writes
/// `operator/runs.jsonl`, beside its own folder, so a run's card number means a card of that dispatcher's board and of
/// no other.
public func operatorRunsBelong(toDispatcher folder: String, home: URL) -> Bool {
    folder == DispatcherFolder.standard(home: home)
}

/// Whether the run's card is the open board's card of that number: same project on the board, the same repo in the
/// dispatcher's state when both name one, and on the dispatcher's board by the time of the run.
func operatorSameCard(_ run: OperatorRun, target: String, dispatcher: DispatcherData, board: OperatorBoard?) -> Bool {
    guard let board, board.projects[target] == run.project || board.projects[run.card] == run.project else { return false }
    if let repo = run.repo, let known = dispatcher.cards[target]?.repo, repo.lowercased() != known.lowercased() { return false }
    // The dispatcher must have had this card when the run took place: a card that came with a later board switch
    // carries the same number but is not the run's card.
    if let started = dispatcher.cards[target]?.startedAt, started <= run.at { return true }
    // events.jsonl names a card by its id or its short link.
    let names: Set<String> = [target, run.card, dispatcher.cards[target]?.shortLink].compactMap { $0 }.reduce(into: []) { $0.insert($1) }
    return dispatcher.events.contains { names.contains($0.card) && $0.at <= run.at }
}

/// The screen for these runs at `now`. `dispatcher` is nil when its files could not be read, and `board` when no board
/// is open; 'Change this' is then off.
public func operatorScreen(runs: [OperatorRun], dispatcher: DispatcherData?, board: OperatorBoard? = nil, now: Date) -> OperatorScreenModel {
    let share = operatorShare(runs, now: now)
    let rows = operatorHistory(runs, now: now).map { run -> OperatorScreenRow in
        let target = dispatcher.flatMap { operatorTarget(run.card, dispatcher: $0) } ?? run.card
        let change: OperatorChangeThis
        if let dispatcher {
            if let why = overrideProblem(card: target, dispatcher: dispatcher) {
                change = .unavailable(why)
            } else if !operatorSameCard(run, target: target, dispatcher: dispatcher, board: board) {
                change = .unavailable(coreText("This run's card is not on the board that is open now.", table: "Operator"))
            } else {
                change = .available
            }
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
    if operatorOverride(text).utf16.count > commentLimit { return coreText("A comment holds at most 16,384 characters.", table: "Operator") }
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

/// What reading runs.jsonl found.
public enum OperatorRunsRead: Equatable, Sendable {
    /// No file yet: no runs.
    case missing
    /// Same date and size as the last read.
    case unchanged
    case read(Data, stamp: String)
    /// The file or its folder can't be reached. Keep the last runs and show this.
    case unreadable(String)
}

/// Reads the runs file unless its date and size match `after`. Only a file that is confirmed absent is `missing`; any
/// other failure, such as a folder without permission, is `unreadable`.
public func readOperatorRunsFile(_ url: URL, after stamp: String?) -> OperatorRunsRead {
    func unreadable(_ error: Error) -> OperatorRunsRead {
        .unreadable(coreText("The runs file could not be read: %@", table: "Operator", error.localizedDescription))
    }
    let attributes: [FileAttributeKey: Any]
    do {
        attributes = try FileManager.default.attributesOfItem(atPath: url.path)
    } catch {
        return isNoSuchFile(error) ? .missing : unreadable(error)
    }
    let now = "\(attributes[.modificationDate] as? Date ?? .distantPast) \(attributes[.size] as? Int ?? 0)"
    if now == stamp { return .unchanged }
    do {
        return .read(try Data(contentsOf: url), stamp: now)
    } catch {
        return isNoSuchFile(error) ? .missing : unreadable(error)
    }
}

private func isNoSuchFile(_ error: Error) -> Bool {
    let e = error as NSError
    if e.domain == NSCocoaErrorDomain, e.code == NSFileReadNoSuchFileError || e.code == NSFileNoSuchFileError { return true }
    if e.domain == NSPOSIXErrorDomain, e.code == Int(ENOENT) { return true }
    if let under = e.userInfo[NSUnderlyingErrorKey] as? NSError, under.domain == NSPOSIXErrorDomain { return under.code == Int(ENOENT) }
    return false
}

/// What became of an override comment: whether the store took it, and whether the board it was sent from is still
/// open, so the app may touch that board's views. A comment the store took is delivered whatever is open now.
public struct OverrideDelivery: Equatable, Sendable {
    public var delivered: Bool
    public var updateBoard: Bool
    public init(delivered: Bool, updateBoard: Bool) { self.delivered = delivered; self.updateBoard = updateBoard }
}

public func overrideDelivery(status: Int?, sameBoard: Bool) -> OverrideDelivery {
    OverrideDelivery(delivered: status == 200, updateBoard: sameBoard)
}
