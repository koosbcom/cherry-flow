import Foundation

// The Decisions screen's own rules (part D of step 6). Stubs until built.

public enum Asker: String, CaseIterable, Sendable { case builder, verifier, decider, dispatcher }
public func whoAsked(_ ask: String) -> Asker { .dispatcher }
public func toBrief(_ queue: [String], current: String?) -> [String] { [] }
public func optionLabels(_ d: Decision) -> [String] { [] }
public func leadsTo(_ label: String, in brief: DecisionBrief?) -> String? { nil }
public func fixDue(_ talk: HelperTalk) -> (problems: [String], brief: Bool)? { nil }
public func hasSaid(_ talk: HelperTalk) -> Bool { false }
