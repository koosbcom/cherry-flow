import Foundation

// CF-590: each scenario of a deliverable as a card in a grid: its id, a short label and its test state.
// A click opens `full`. Results are still marked in the test panel's rows; the cards only show them.

/// Most characters a scenario card shows on its face.
public let scenarioCardLabelMax = 40

/// One scenario as a card.
public struct ScenarioCard: Equatable, Identifiable, Sendable {
    /// S1, S2…
    public var id: String
    /// The scenario cut to at most `scenarioCardLabelMax` characters, without the id. Empty when the text is only the id.
    public var short: String
    /// The whole scenario, then what to look for and what the agent saw, when they exist.
    public var full: String
    public var result: ScenarioResult
    public init(id: String, short: String, full: String, result: ScenarioResult) {
        self.id = id; self.short = short; self.full = full; self.result = result
    }
}

/// One card per scenario of the plan, in the plan's order. A scenario with no check in `run` is Not tested.
public func scenarioCards(plan: TestPlan, run: TestRun?) -> [ScenarioCard] {
    plan.items.map { item in
        let result = run?.checks.first { $0.scenario == item.id }?.result ?? .notTested
        let text = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
        var parts = [text]
        if let look = present(item.lookFor ?? item.expect) { parts.append(coreText("Look for: %@", table: "ScenarioCards", look)) }
        if let saw = present(item.evidence) { parts.append(coreText("The agent saw: %@", table: "ScenarioCards", saw)) }
        return ScenarioCard(id: item.id, short: shortLabel(withoutID(text, item.id), max: scenarioCardLabelMax),
                            full: parts.filter { !$0.isEmpty }.joined(separator: "\n\n"), result: result)
    }
}

/// The results the cards show. While a stage waits, or before one does, only a run of the plan's stage and round counts.
/// Once the deliverable is accepted no stage is current, so its last saved run shows as it was.
public func scenarioCardsRun(_ d: Deliverable, plan: TestPlan) -> TestRun? {
    if d.acceptedAt != nil, plan.phase != .testing { return d.testRun }
    guard let run = d.testRun, run.stage == plan.stage, run.round == plan.round else { return nil }
    return run
}

/// The text without a leading copy of the scenario's id ("S1: …", "S1 - …", "S1. …", "S1 …"), so the card shows the id once.
/// Text that is only the id comes back empty; text where the id runs into more of a word ("S10" for S1) comes back unchanged.
private func withoutID(_ text: String, _ id: String) -> String {
    guard !id.isEmpty, text.hasPrefix(id) else { return text }
    let rest = text.dropFirst(id.count)
    // A space or one of these marks ends the id; any other character means the id runs into more of a word.
    let separates: (Character) -> Bool = { $0.isWhitespace || ":-.–—)".contains($0) }
    guard let first = rest.first else { return "" }
    guard separates(first) else { return text }
    return String(rest.drop(while: separates))
}

private func present(_ s: String?) -> String? {
    guard let s = s?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
    return s
}
