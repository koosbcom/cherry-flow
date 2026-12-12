import Foundation

/// The named steps between the lock and the review, shown as a checklist while the helpers work.
public enum PlanStep: String, CaseIterable, Sendable { case research, cards, check, estimate }

/// One line of that checklist.
public struct PlanStepRow: Equatable, Sendable {
    public enum State: Equatable, Sendable { case pending, active, done, failed }
    public var step: PlanStep
    public var title: String
    public var state: State
    public init(step: PlanStep, title: String, state: State) { self.step = step; self.title = title; self.state = state }
}

/// The checklist for a draft. `current` is the step a helper is on, or was on last; without one the phase tells.
/// Steps before it are done and steps after it wait. It is active while someone works on it, failed after a problem,
/// and waits otherwise (stopped, or after a restart). A plan in review or created is done throughout.
public func planChecklist(phase: FeaturePhase, current: PlanStep?, working: Bool, failed: Bool, round: Int) -> [PlanStepRow] {
    let reached: PlanStep?
    switch phase {
    case .deliverable: reached = current
    case .review, .created: reached = working ? current : nil
    case .research: reached = current ?? .research
    case .cards: reached = current ?? .cards
    case .check: reached = current ?? .check
    }
    let all = PlanStep.allCases
    let at = reached.flatMap { all.firstIndex(of: $0) } ?? (phase == .review || phase == .created ? all.count : -1)
    return all.enumerated().map { i, step in
        let state: PlanStepRow.State
        if at < 0 || i > at { state = .pending }
        else if i < at { state = .done }
        else { state = working ? .active : failed ? .failed : .pending }
        return PlanStepRow(step: step, title: title(step, round: round), state: state)
    }
}

private func title(_ step: PlanStep, round: Int) -> String {
    switch step {
    case .research: coreText("Researching current practice", table: "Feature")
    case .cards: coreText("Writing the cards", table: "Feature")
    case .check: round > 0 ? coreText("Checking the plan (round %lld)", table: "Feature", round) : coreText("Checking the plan", table: "Feature")
    case .estimate: coreText("Estimating", table: "Feature")
    }
}

/// The estimate in one line for the review's footer: "Likely 6 h · 85% sure by 9 h · from 14 past cards".
public func estimateSentence(_ e: FeatureEstimate) -> String {
    var parts = [coreText("Likely %@ h", table: "Feature", hoursText(e.total.p50)),
                 coreText("85%% sure by %@ h", table: "Feature", hoursText(e.total.p85)),
                 // Two keys, so English stays right with no hook (Linux, tests); the app's catalog also varies the second by plural.
                 e.sample == 1 ? coreText("from 1 past card", table: "Feature") : coreText("from %lld past cards", table: "Feature", e.sample)]
    if e.lowConfidence { parts.append(coreText("low confidence", table: "Feature")) }
    return parts.joined(separator: " · ")
}


extension FeatureDraft {
    /// "Back to the deliverable" in the review: the draft is open again with every answer, and the plan and its estimate are dropped,
    /// since they were made from the old deliverable. The bumped revision stops any reply on the way. Refused before the lock and once created.
    @discardableResult public mutating func unlock(now: Date) -> Bool {
        guard locked, phase != .created else { return false }
        locked = false
        phase = .deliverable
        plan = nil
        estimate = nil
        revision += 1
        touchedAt = now
        return true
    }
}
