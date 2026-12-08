import Foundation

/// Decisions that need the same harmless answer.
public struct DecisionGroup: Equatable, Identifiable, Sendable {
    public var id: String { reply }
    public var label: String
    public var reply: String
    public var decisions: [Decision]
}

public func groups(_ decisions: [Decision]) -> [DecisionGroup] { [] }

public func withoutChecks(_ decisions: [Decision]) -> [Decision] { [] }

public struct GroupResult: Equatable, Sendable {
    public var sent: [String] = []
    /// Cards whose answer was held back because Trello asked for a pause.
    public var held: [String] = []
    public init(sent: [String] = [], held: [String] = []) { self.sent = sent; self.held = held }
}

/// Sends one after the other. `send` returns nil for an answer that was taken back meanwhile.
public func sendTogether(_ cards: [String], pause: () async -> Void, send: (String) async -> SendResult?) async -> GroupResult { GroupResult() }

public let trelloBusy = "stub"
