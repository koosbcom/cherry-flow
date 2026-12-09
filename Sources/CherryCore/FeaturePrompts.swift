import Foundation

// New feature (step 4): what each helper is told, and how its reply is read. Stubs until the feature commit.

public let replyStart = "=== REPLY ==="
public let replyEnd = "=== END ==="

/// Why a helper's reply could not be used. The message is sent back to the helper once.
public struct ReplyProblem: Error, Equatable, Sendable {
    public var message: String
    public init(_ message: String) { self.message = message }
}

public enum FeatureReplyKind {
    public static let interview: Set<String> = []
    public static let research: Set<String> = []
    public static let plan: Set<String> = []
    public static let verdict: Set<String> = []
}

public func parseFeatureReply(_ text: String, expecting: Set<String>) -> Result<FeatureReply, ReplyProblem> { .failure(ReplyProblem("")) }
public func retryPrompt(_ problem: ReplyProblem) -> String { "" }
public func interviewerPrompt(project: String, description: String, attachments: [String], repos: [String], history: String) -> String { "" }
public func interviewerTurn(answer: FeatureAnswer? = nil, reopen: DeliverableField? = nil, draft: FeatureDraft) -> String { "" }
public func researcherPrompt(deliverable: DeliverableDraft, repos: [String]) -> String { "" }
public func plannerPrompt(deliverable: DeliverableDraft, research: [ResearchNote], repos: [String], existing: [String], history: [PastCard]) -> String { "" }
public func plannerRevision(findings: [RefuterVerdict.Finding]) -> String { "" }
public func plannerRevision(request: String) -> String { "" }
public func refuterPrompt(plan: FeaturePlan, deliverable: DeliverableDraft) -> String { "" }
public func featureHistory(deliverables: [Deliverable], cards: [TrelloCard], answers: [String: String], project: String) -> String { "" }
public func featureStart(_ setup: HelperSetup, role: FeatureRole, repo: String, title: String, promptFile: String) -> [String]? { nil }
