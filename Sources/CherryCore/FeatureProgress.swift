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

public func planChecklist(phase: FeaturePhase, current: PlanStep?, working: Bool, failed: Bool, round: Int) -> [PlanStepRow] { [] }

public func estimateSentence(_ e: FeatureEstimate) -> String { "" }

