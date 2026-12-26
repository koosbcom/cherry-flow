import Foundation

// CF-590: each scenario of a deliverable as a card in a grid: its id, a short label and its test state.
// A click opens `full`. Results are still marked in the test panel's rows; the cards only show them.

/// Most characters a scenario card shows on its face.
public let scenarioCardLabelMax = 40

/// One scenario as a card.
public struct ScenarioCard: Equatable, Identifiable, Sendable {
    /// S1, S2…
    public var id: String
    /// The scenario cut to at most `scenarioCardLabelMax` characters, without the id.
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
        return ScenarioCard(id: item.id, short: shortLabel(text, max: scenarioCardLabelMax),
                            full: parts.filter { !$0.isEmpty }.joined(separator: "\n\n"), result: result)
    }
}

private func present(_ s: String?) -> String? {
    guard let s = s?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
    return s
}
