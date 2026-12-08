import Foundation

public struct CycleTime: Equatable, Sendable {
    public var median: TimeInterval
    public var agents: TimeInterval
    public var you: TimeInterval
    public var tasks: Int
}

/// `only` holds the short links to count, or nil for all.
public func cycleTime(_ events: [PhaseEvent], only: Set<String>?, now: Date, days: Int = 30) -> CycleTime? { nil }
