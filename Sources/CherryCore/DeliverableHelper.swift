import Foundation

/// What a helper proposes. Every part can be missing.
public struct DeliverableSuggestion: Equatable, Sendable {
    public var name, promise, steps, link, rollout: String?
    public init(name: String? = nil, promise: String? = nil, steps: String? = nil, link: String? = nil, rollout: String? = nil) { self.name = name; self.promise = promise; self.steps = steps; self.link = link; self.rollout = rollout }
}
public struct HelperCard: Sendable {
    public var id: String, shortLink: String, title: String, list: String, desc: String
    public init(id: String, shortLink: String, title: String, list: String, desc: String) { self.id = id; self.shortLink = shortLink; self.title = title; self.list = list; self.desc = desc }
}
public func draftPrompt(project: String, feature: String, cards: [HelperCard]) -> String { "" }
public func finishPrompt(_ d: Deliverable, cards: [HelperCard], comments: [TrelloComment]) -> String { "" }
public func fixPrompt(_ d: Deliverable, problem: String, cards: [HelperCard]) -> String { "" }
public func parseSuggestion(_ answer: String, cards: [HelperCard]) -> DeliverableSuggestion { DeliverableSuggestion() }
public func parseFixCard(_ answer: String) -> String? { nil }
