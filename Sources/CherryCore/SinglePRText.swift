import Foundation

// CF-276: the words for the single PR mode on the deliverable panel, the locked strip and the Deliverables screen.

/// The mode line: "Single PR: on" or "Single PR: off".
public func singlePRModeShown(_ on: Bool) -> String {
    on ? coreText("Single PR: on", table: "SinglePR") : coreText("Single PR: off", table: "SinglePR")
}

/// The short help of the toggle.
public func singlePRExplanation() -> String {
    coreText("All tasks share one PR per repo; it is merged only at the production rollout.", table: "SinglePR")
}
