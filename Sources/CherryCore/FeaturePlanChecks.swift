import Foundation

public struct PlanProblem: Equatable, Sendable {
    public var card: String?
    public var message: String
    public init(card: String?, message: String) { self.card = card; self.message = message }
}

public func checkPlan(_ plan: FeaturePlan, deliverable: DeliverableDraft, project: String, repos: Set<String>, existing: Set<String>) -> [PlanProblem] { [PlanProblem(card: nil, message: "not yet")] }
public func waves(_ plan: FeaturePlan) -> [[String]] { [] }
public func orderForCreation(_ plan: FeaturePlan) -> [String] { [] }
public func resolve(desc: String, ids: [String: String]) -> String { desc }
