import CherryCore
import Foundation

// Step 12, part D: the test panel's model side (specs/step-12-test-panel-decisions.md). Stubs until part D fills them in.
// Compiled on Linux by specs/linux-check: no SwiftUI here.

/// Whether Open it…'s address answers. Only http(s) links are checked (HEAD, 3 s).
enum LinkState: Equatable { case notChecked, checking, answers, noAnswer(String), notWeb }

/// What the panel needs that is not in the deliverable book.
struct TestPanelState {
    var links: [String: LinkState] = [:]       // by link
    var wording: Set<String> = []              // deliverables whose wording a helper is writing
    var suggesting: Set<String> = []           // deliverables whose scenarios a helper is suggesting
    var problems: [String: String] = [:]       // what failed, by deliverable, shown in the panel
}

extension AppModel {
    /// The plan for this deliverable now, from its stage note and cached wording.
    func testPlan(_ d: Deliverable) -> TestPlan { CherryCore.testPlan(d, note: nil) }
    /// His results against that plan, after a pins check (decision 6).
    func testRun(_ d: Deliverable) -> TestRun? { d.testRun }
    /// What they add up to.
    func testOutcome(_ d: Deliverable) -> TestOutcome { CherryCore.testOutcome(d.testRun, plan: testPlan(d)) }

    /// One scenario's result. `saw` is required for Doesn't work (the view enforces it), optional for Couldn't try.
    func mark(_ id: String, scenario: String, _ result: ScenarioResult, saw: String = "") {}
    /// A dragged or chosen image file, copied to test-shots.
    func addScreenshot(_ id: String, scenario: String, file: URL) {}
    /// A pasted image (PNG data), saved to test-shots.
    func addScreenshot(_ id: String, scenario: String, png: Data) {}
    func removeScreenshot(_ id: String, scenario: String, path: String) {}
    /// A file the panel may show as an image: an existing file under test-shots, the proof folder, or a worktree of the
    /// stage card. Nil for anything else.
    func imageURL(_ path: String) -> URL? { nil }

    /// Approve: every scenario works, or `without` holds his reason for those that couldn't be tried (decision 4).
    func approveTested(_ id: String, without reason: String? = nil) {}
    /// Decision 8: one reject with every failure, then one fix card.
    func sendBack(_ id: String) {}

    /// Open it…: the plan's link, a web address or a local path.
    func openTestLink(_ d: Deliverable) {}
    func linkState(_ d: Deliverable) -> LinkState { .notChecked }
    func checkLink(_ d: Deliverable) {}

    /// Decision 7: he keeps the suggested scenarios, edited or not.
    func keepScenarios(_ id: String, _ scenarios: [AcceptanceScenario]) {}
    /// "Write the wording again" after a failure.
    func retryWording(_ id: String) {}
}
