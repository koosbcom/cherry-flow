import Foundation

public enum DecisionKind: Equatable, Sendable { case merge, retryStart, retryAgent, checkAgain, access, reviewFailed, question, other }

public struct DecisionOption: Equatable, Sendable {
    /// Step 1 can only copy text and open pages.
    public enum Action: Equatable, Sendable { case copyAndOpen(String), openPR(URL), openCard }
    public var label: String
    public var detail: String
    public var action: Action

    static let openCard = DecisionOption(label: "Open the card", detail: "Read everything and answer there.", action: .openCard)
}

public struct Decision: Equatable, Sendable {
    public var kind: DecisionKind
    public var question: String
    public var reason: String
    public var recommended: DecisionOption?
    public var alternatives: [DecisionOption]
    public var lowRisk: Bool
    public var card: TaskItem?
    public var frees = 0
    public var askedAt: Date?

    public init(kind: DecisionKind, question: String = "", reason: String = "", recommended: DecisionOption? = nil, alternatives: [DecisionOption] = [], lowRisk: Bool = false, frees: Int = 0, askedAt: Date? = nil) {
        self.kind = kind; self.question = question; self.reason = reason; self.recommended = recommended; self.alternatives = alternatives; self.lowRisk = lowRisk; self.frees = frees; self.askedAt = askedAt
    }
}

/// The newest ask on a card, without the dispatcher's signature and closing line.
public func latestAsk(_ comments: [TrelloComment]) -> TrelloComment? { nil }
public func classify(ask: String, pr: URL?) -> Decision { Decision(kind: .other) }
public func orderDecisions(_ items: [Decision]) -> [Decision] { items }
