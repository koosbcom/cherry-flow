import Foundation

// Part A: the brief. Stub until built.

func briefPromptBody(_ c: HelperContext, facts: DecisionFacts, options: [String]) -> String { briefMarker }
func parseBriefBody(_ reply: String, options: [String]) -> (brief: DecisionBrief?, problems: [String]) { (nil, ["not built yet"]) }
/// The facts the app shows beside a brief, from its own data: project, feature, deliverable, waiting time, what it unblocks. Part A.
public func decisionFacts(_ d: Decision, deliverables: [Deliverable], repo: String?) -> DecisionFacts {
    DecisionFacts(project: d.card?.project ?? "Other", feature: d.card?.topic, task: d.card?.title ?? "", waitingSince: d.askedAt, frees: d.frees, pr: d.card?.pr, repo: repo)
}
