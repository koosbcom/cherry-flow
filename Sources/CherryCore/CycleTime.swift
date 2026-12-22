import Foundation

public struct CycleTime: Equatable, Sendable {
    public var median: TimeInterval
    public var agents: TimeInterval
    public var you: TimeInterval
    public var tasks: Int
}

public let defaultCycleTimeDays = 30
let cycleTimeWindow = TimeInterval(defaultCycleTimeDays) * 86_400

/// Median from first start to last done, for cards finished in the last `days`.
/// It is split by the average of each card's own share, so one very long card cannot decide the split.
/// `only` holds the short links to count, or nil for all.
public func cycleTime(_ events: [PhaseEvent], only: Set<String>?, now: Date, days: Int = defaultCycleTimeDays) -> CycleTime? {
    let since = now.addingTimeInterval(-Double(days) * 86_400)
    var totals: [TimeInterval] = [], shares: [Double] = []
    for (card, unsorted) in Dictionary(grouping: events, by: \.card) where only?.contains(card) ?? true {
        let steps = unsorted.enumerated().sorted { ($0.element.at, $0.offset) < ($1.element.at, $1.offset) }.map(\.element)
        guard let first = steps.firstIndex(where: { $0.to == .starting || $0.to == .building }),
              let last = steps.lastIndex(where: { $0.to == .done }), first < last, steps[last].at >= since, steps[last].at <= now else { continue }
        var agents = 0.0, you = 0.0
        for i in first..<last {
            let spent = steps[i + 1].at.timeIntervalSince(steps[i].at)
            switch steps[i].to {
            case .starting, .building, .ci, .verifying, .deciding, .waiting: agents += spent
            case .asking, .approval: you += spent
            case .done, .stopped, .unknown: break // nobody's time
            }
        }
        totals.append(steps[last].at.timeIntervalSince(steps[first].at))
        shares.append(agents + you > 0 ? agents / (agents + you) : 1)
    }
    guard !totals.isEmpty else { return nil }
    totals.sort()
    let mid = totals.count / 2
    let median = totals.count % 2 == 1 ? totals[mid] : (totals[mid - 1] + totals[mid]) / 2
    let agents = median * shares.reduce(0, +) / Double(shares.count)
    return CycleTime(median: median, agents: agents, you: median - agents, tasks: totals.count)
}
