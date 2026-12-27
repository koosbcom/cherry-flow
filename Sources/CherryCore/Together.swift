import Foundation

/// Decisions that need the same harmless answer.
public struct DecisionGroup: Equatable, Identifiable, Sendable {
    public var id: String { reply }
    public var label: String
    public var reply: String
    public var decisions: [Decision]
}

/// Only what the dispatcher itself words the same way. For `env` and `ci-flaky` the builder picks the name, so an agent could put anything behind it.
/// `retryStart` is missing on purpose: it needs a look at T3 first.
public func groups(_ decisions: [Decision]) -> [DecisionGroup] {
    var found: [DecisionGroup] = []
    for d in decisions where (d.kind == .retryAgent || d.kind == .checkAgain) && d.lowRisk && !namedByAgent(d) && !lacksChecks(d) {
        guard let r = d.recommended, d.offers(r), case .copyAndOpen(let reply) = r.action else { continue }
        if let i = found.firstIndex(where: { $0.reply == reply }) { found[i].decisions.append(d) } else { found.append(DecisionGroup(label: r.label, reply: reply, decisions: [d])) }
    }
    return found.filter { $0.decisions.count > 1 }
}

/// Their repo has no required check, so checking again only asks again an hour later.
public func withoutChecks(_ decisions: [Decision]) -> [Decision] {
    decisions.filter { d in lacksChecks(d) && d.recommended.map(d.offers) == true }
}

private func lacksChecks(_ d: Decision) -> Bool {
    let line = d.ask?.text.prefix { $0 != "\n" } ?? ""
    return d.kind == .checkAgain && line.hasPrefix("No green required CI on ") && line.contains("(state: none)")
}

private func namedByAgent(_ d: Decision) -> Bool {
    d.ask?.text.prefixMatch(of: /(?:Stopped after \d+ blocks\.\s+)?Builder is blocked \((?!agent-error\)|no-result\))/) != nil
}

public struct GroupResult: Equatable, Sendable {
    public var sent: [String] = []
    /// Cards whose answer was held back because CherryAgent asked for a pause.
    public var held: [String] = []
    public init(sent: [String] = [], held: [String] = []) { self.sent = sent; self.held = held }
}

/// Sends one after the other. `send` returns nil for an answer that was taken back meanwhile.
public func sendTogether(_ cards: [String], pause: () async -> Void, send: (String) async -> SendResult?) async -> GroupResult {
    var result = GroupResult()
    for (i, card) in cards.enumerated() {
        if i > 0 { await pause() }
        switch await send(card) {
        case .sent: result.sent.append(card)
        // CherryAgent asked for a pause, also while checking a post it did not confirm: the rest waits.
        case .notSent(storeBusy): result.held = Array(cards[(i + 1)...]); return result
        case .unsure(let why) where why.contains(storeBusy): result.held = Array(cards[(i + 1)...]); return result
        default: break
        }
    }
    return result
}

/// The reply an agent may send for this ask, or nil. The same rule as answering together, for one card.
/// The text is the dispatcher's own recommended reply, never the agent's.
public func agentReply(ask: CardComment, pr: URL?, answer: Answerable) -> String? {
    var d = classify(ask: ask.text, pr: pr)
    d.ask = ask; d.answer = answer
    guard d.kind == .retryAgent || d.kind == .checkAgain, d.lowRisk, !namedByAgent(d), !lacksChecks(d),
          let r = d.recommended, d.offers(r), case .copyAndOpen(let reply) = r.action else { return nil }
    return reply
}
