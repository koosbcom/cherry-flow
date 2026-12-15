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

// CF-289: where a new draft gets the mode, and when the panel shows the switch.

/// Puts `singlePRByDefault` on a draft whose field is empty and whose interview has not started. A draft that started before the
/// mode existed keeps nil and follows today's flow (CF-273).
public func applySinglePRDefault(_ d: inout FeatureDraft) {
    guard d.deliverable.singlePR == nil, !d.interviewStarted else { return }
    d.deliverable.singlePR = singlePRByDefault
}

/// The switch's value on the deliverable panel: the field when set, off for an unlocked draft with an empty field, and nil (hidden)
/// for a locked draft without it.
public func singlePRToggleState(_ d: FeatureDraft) -> Bool? {
    d.deliverable.singlePR ?? (d.locked ? nil : false)
}

// CF-294: the locked strip shows the mode in words, not a mini switch.

/// The strip's mode text: "Single PR: on" or "Single PR: off", or nil when the switch is hidden (locked without the field).
public func singlePRStripText(_ d: FeatureDraft) -> String? {
    singlePRToggleState(d).map(singlePRModeShown)
}
