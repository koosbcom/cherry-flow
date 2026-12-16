import Foundation

// CF-328: the single PR of a deliverable gets the same risk comment as a task PR. Placeholder for the red step.

public func singlePRRiskRequest(repo: String, url: URL, dispatcherDir: String, overridesPath: String,
                                verifier: ResolvedPick?) -> RiskRequest {
    RiskRequest(mode: .gate, dir: dispatcherDir, overridesPath: overridesPath, card: "", prURL: url.absoluteString, kind: .task)
}

public func singlePRRiskRetryWait(_ out: RiskOutput) -> Double? { nil }
