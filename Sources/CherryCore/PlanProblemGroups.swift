import Foundation

// CF-421 phase 0 (red): the shapes the tests name, with nothing behind them yet.

public enum PlanFixKind: Hashable, Sendable {
    case askPlanner
    case registerRepo(repo: String, project: String)
    case editCard
}

public struct PlanFix: Hashable, Sendable {
    public var kind: PlanFixKind
    public var how: String
    public var request: String?
}

public struct ProjectRepos: Equatable, Sendable {
    public var repos: Set<String>
    public var owners: [String: String]
    public var business: String
    public init(repos: Set<String>, owners: [String: String] = [:], business: String) { self.repos = repos; self.owners = owners; self.business = business }
}

public struct PlanProblemGroup: Equatable, Sendable {
    public var message: String
    public var blocking: Bool
    public var fix: PlanFix?
    public var cards: [String]
    public var request: String?
}

public func checkPlan(_ plan: FeaturePlan, deliverable: DeliverableDraft, project: String, repos: ProjectRepos, existing: Set<String>) -> [PlanProblem] {
    checkPlan(plan, deliverable: deliverable, project: project, repos: repos.repos, existing: existing)
}

public func groupProblems(_ problems: [PlanProblem]) -> [PlanProblemGroup] { [] }

public func featureProjectRepos(project: String, tasks: [TaskItem], served: Set<String>, added: [String: Set<String>],
                                businesses: [String: String] = [:], configBusinesses: Set<String> = []) -> ProjectRepos {
    ProjectRepos(repos: [], business: "")
}
