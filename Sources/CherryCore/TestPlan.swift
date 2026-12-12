import Foundation

// Step 12, part A: reading the stage note, building the test plan, and his results. Stubs until part A fills them in.

/// Reads a stage agent's note (the `CARD NOTE:` lines, possibly with a `Builder | ` prefix and other text around them).
public func parseStageNote(_ text: String) -> StageNote { StageNote() }

/// The plan for the deliverable now. `note` is the note of the stage waiting for him (nil when none waits).
public func testPlan(_ d: Deliverable, note: StageNote?) -> TestPlan { TestPlan(phase: .preview(place: "")) }

/// What his results add up to against this plan. No run: every scenario is Not tested.
public func testOutcome(_ run: TestRun?, plan: TestPlan) -> TestOutcome { .untested(plan.items.map(\.id)) }

/// `cherry-flow@abc1234, deals@9f8e7d6` from full pins.
public func shortPins(_ pins: [String]) -> String { pins.joined(separator: ", ") }

/// For the stage card's reject answer and the fix-card helper: every scenario that doesn't work, with stage, pins, steps,
/// what was expected, what he saw and his screenshots' paths.
public func failureReport(_ d: Deliverable, run: TestRun, plan: TestPlan) -> String { "" }

/// One line for the vault's stage event: "S1 works, S2 couldn't try (iPad not here). Approved without S2: …".
public func resultsLine(_ run: TestRun, plan: TestPlan) -> String { "" }

extension DeliverableBook {
    /// Records one result. Starts the run for the plan's stage, round and pins if there is none, or if it was for another
    /// stage or round. Ignored when the plan is not testing or the scenario is not in it.
    public mutating func record(_ id: String, scenario: String, result: ScenarioResult, saw: String, plan: TestPlan, now: Date) {}
    /// Adds or removes one screenshot path on a scenario's check (the file itself is the app's business).
    public mutating func setScreenshots(_ id: String, scenario: String, paths: [String], plan: TestPlan) {}
    /// Decision 6: when the plan's pins differ from the run's, every result goes back to Not tested and `resetBecause` says
    /// why. True when it reset.
    @discardableResult public mutating func syncTestRun(_ id: String, plan: TestPlan) -> Bool { false }
    /// Decision 4: "Approve without S2": stores the reason. Refused (false) unless the outcome is `someCouldntTry` and the reason is not empty.
    @discardableResult public mutating func approveWithout(_ id: String, reason: String, plan: TestPlan) -> Bool { false }
    /// Decision 7: he keeps (and maybe edited) the suggested scenarios.
    public mutating func keepScenarios(_ id: String, _ scenarios: [AcceptanceScenario]) {}
    /// Decision 7: a helper's scenarios for a deliverable that has none, marked suggested. Ignored when it has some.
    public mutating func suggestScenarios(_ id: String, _ scenarios: [AcceptanceScenario]) {}
    /// Stores Haiku's wording.
    public mutating func setWording(_ id: String, _ wording: TestWording) {}
}
