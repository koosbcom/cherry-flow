import Foundation

// New feature, part A: how long the planned cards will take, from past cards (decisions 9 and 10).
// A Monte Carlo over the dependency graph. Each run draws every card from look-alike past cards and takes the
// longest path; percentiles are read across runs, never added per card.

/// The card's `Type:` line: build, fix, infra, ci or audit.
public func typeLine(_ desc: String) -> String? {
    desc.firstMatch(of: /(?m)^Type:[ \t]*(\S+)/).map { String($0.1).lowercased() }
}

/// History for estimates: every card that started, with its time split as `cycleTime` splits it.
/// A card not done yet gets its age so far, split by the phases it went through.
public func pastCards(events: [PhaseEvent], cards: [TrelloCard], now: Date) -> [PastCard] {
    let byCard = Dictionary(grouping: events, by: \.card)
    return cards.compactMap { card in
        let steps = (byCard[card.shortLink] ?? []).enumerated()
            .sorted { ($0.element.at, $0.offset) < ($1.element.at, $1.offset) }.map(\.element).filter { $0.at <= now }
        guard let first = steps.firstIndex(where: { $0.to == .starting || $0.to == .building }) else { return nil }
        let last = steps.lastIndex(where: { $0.to == .done }).flatMap { $0 > first ? $0 : nil }
        var agents = 0.0, you = 0.0
        for i in first..<(last ?? steps.count) {
            let spent = (i + 1 < steps.count ? steps[i + 1].at : now).timeIntervalSince(steps[i].at)
            switch steps[i].to {
            case .starting, .building, .ci, .verifying, .deciding, .waiting: agents += spent
            case .asking, .approval: you += spent
            case .done, .stopped, .unknown: break // nobody's time
            }
        }
        let (project, title) = parseTitle(card.name)
        return PastCard(id: card.shortLink, project: project, repo: repoLine(card.desc) ?? "", type: typeLine(card.desc) ?? "",
                        title: title, agents: agents, you: you, done: last != nil)
    }
}

/// How far actuals missed, per repo: actual ÷ estimated p50 of accepted deliverables.
public struct Calibration: Codable, Equatable, Sendable {
    public var ratios: [String: [Double]]
    /// Deliverables already recorded, so each counts once.
    public var recorded: Set<String> = []
    public init(ratios: [String: [Double]] = [:]) { self.ratios = ratios }

    /// As synthesized, except that files written before `recorded` existed load with none.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ratios = try c.decode([String: [Double]].self, forKey: .ratios)
        recorded = try c.decodeIfPresent(Set<String>.self, forKey: .recorded) ?? []
    }

    /// Records an accepted deliverable's miss once: false, and nothing changes, when that deliverable was recorded before.
    @discardableResult public mutating func record(deliverable: String, repo: String, estimated: TimeInterval, actual: TimeInterval) -> Bool {
        guard estimated > 0, actual >= 0, recorded.insert(deliverable).inserted else { return false }
        record(repo: repo, estimated: estimated, actual: actual)
        return true
    }

    public mutating func record(repo: String, estimated: TimeInterval, actual: TimeInterval) {
        guard estimated > 0, actual >= 0 else { return }
        ratios[repo, default: []].append(actual / estimated)
    }

    /// What draws for this repo are multiplied by: the median ratio once there are 3, kept within 0.5…3.
    public func factor(repo: String) -> Double {
        guard let r = ratios[repo], r.count >= 3 else { return 1 }
        let s = r.sorted(), mid = s.count / 2
        let median = s.count % 2 == 1 ? s[mid] : (s[mid - 1] + s[mid]) / 2
        return min(3, max(0.5, median))
    }
}

/// SplitMix64: a small generator that gives the same numbers for the same seed on every platform.
struct SplitMix64 {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    /// A whole number in 0..<n.
    mutating func below(_ n: Int) -> Int { Int(next().multipliedFullWidth(by: UInt64(n)).high) }
}

/// The past cards a planned card is drawn from: its look-alikes found in history, else the repo and type,
/// else the repo, else the project named in its title. A fallback level is used only when it holds a done card;
/// running cards in it still count. Empty when the project has no past cards at all.
func referenceClass(_ card: CardDraft, history: [PastCard]) -> [PastCard] {
    let likes = Set(card.lookAlikes)
    let alike = history.filter { likes.contains($0.id) }
    if !alike.isEmpty { return alike }
    let type = typeLine(card.desc), project = parseTitle(card.title).project
    let levels: [(PastCard) -> Bool] = [
        { $0.repo == card.repo && type != nil && $0.type == type },
        { $0.repo == card.repo },
        { $0.project == project },
    ]
    for keep in levels {
        let found = history.filter(keep)
        if found.contains(where: \.done) { return found }
    }
    return history.filter(levels[2])
}

/// Nearest-rank percentile of sorted values.
func percentile(_ sorted: [Double], _ p: Double) -> Double {
    sorted[max(0, min(sorted.count - 1, Int((p * Double(sorted.count)).rounded(.up)) - 1))]
}

/// p50–p85 of the feature, per card, its agent/you split and the usual critical path.
/// Nil without history, or when a card's project has no past cards to draw from.
/// The same seed always gives the same estimate.
public func estimateFeature(_ plan: FeaturePlan, history: [PastCard], calibration: Calibration, runs: Int = 10_000, seed: UInt64) -> FeatureEstimate? {
    let cards = plan.cards
    guard !history.isEmpty, !cards.isEmpty, runs > 0 else { return nil }
    let index = Dictionary(cards.enumerated().map { ($1.ref, $0) }, uniquingKeysWith: { a, _ in a })
    let classes = cards.map { referenceClass($0, history: history) }
    guard classes.allSatisfy({ !$0.isEmpty }) else { return nil }
    let doneIn = classes.map { $0.filter(\.done) }
    let factors = cards.map { calibration.factor(repo: $0.repo) }
    let order = topologicalOrder(cards, index: index)
    let parents = cards.map { $0.dependsOn.compactMap { index[$0] } }

    var rng = SplitMix64(state: seed)
    var totals: [Double] = [], perCard = Array(repeating: [Double](), count: cards.count)
    var paths: [[Int]: Int] = [:], shareSum = 0.0, shareCount = 0
    var drawn = Set<String>()
    totals.reserveCapacity(runs)
    for _ in 0..<runs {
        var agents = [Double](repeating: 0, count: cards.count), length = agents
        for i in cards.indices {
            let pick = classes[i][rng.below(classes[i].count)]
            drawn.insert(pick.id)
            var a = pick.agents, y = pick.you
            if !pick.done, !doneIn[i].isEmpty { // survivorship: at least its age, stretched toward a finished card
                let age = a + y, finished = doneIn[i][rng.below(doneIn[i].count)]
                let stretch = age > 0 ? max(1, (finished.agents + finished.you) / age) : 1
                a *= stretch; y *= stretch
            }
            agents[i] = a * factors[i]; length[i] = (a + y) * factors[i]
        }
        // Longest path: finish time of each card is its own length after the latest of its parents.
        var finish = [Double](repeating: 0, count: cards.count), via = [Int?](repeating: nil, count: cards.count)
        for i in order {
            var start = 0.0
            for p in parents[i] where via[i] == nil || finish[p] > start { start = finish[p]; via[i] = p }
            finish[i] = start + length[i]
        }
        var end = 0
        for i in cards.indices where finish[i] > finish[end] { end = i }
        var path = [end]
        while let p = via[path[0]], !path.contains(p) { path.insert(p, at: 0) }
        paths[path, default: 0] += 1
        for i in path {
            shareSum += length[i] > 0 ? agents[i] / length[i] : 1; shareCount += 1
        }
        totals.append(finish[end])
        for i in cards.indices { perCard[i].append(length[i]) }
    }
    totals.sort()
    let total = Range85(p50: percentile(totals, 0.5), p85: percentile(totals, 0.85))
    var ranges: [String: Range85] = [:]
    for i in cards.indices {
        let s = perCard[i].sorted()
        ranges[cards[i].ref] = Range85(p50: percentile(s, 0.5), p85: percentile(s, 0.85))
    }
    let common = paths.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key.lexicographicallyPrecedes($1.key) }.first?.key ?? []
    let agentShare = shareCount > 0 ? shareSum / Double(shareCount) : 1
    return FeatureEstimate(total: total, agents: total.p50 * agentShare, you: total.p50 * (1 - agentShare), perCard: ranges,
                           criticalPath: common.map { cards[$0].ref }, sample: drawn.count, lowConfidence: drawn.count < 11)
}

/// Cards ordered so each comes after the planned cards it depends on. A cycle is broken where it is found
/// (the plan checks report it); nothing loops.
func topologicalOrder(_ cards: [CardDraft], index: [String: Int]) -> [Int] {
    var order: [Int] = [], state = [Int](repeating: 0, count: cards.count) // 0 new, 1 visiting, 2 placed
    func visit(_ i: Int) {
        guard state[i] == 0 else { return }
        state[i] = 1
        for d in cards[i].dependsOn { if let p = index[d] { visit(p) } }
        state[i] = 2
        order.append(i)
    }
    cards.indices.forEach(visit)
    return order
}

/// Where an actual fell against the estimate, for the deliverable screen: "estimated 6–9 h, now 7 h, between p50 and p85".
public func landed(actual: TimeInterval, estimate: FeatureEstimate) -> String {
    let where_ = actual < estimate.total.p50 ? "below p50" : actual <= estimate.total.p85 ? "between p50 and p85" : "above p85"
    return "estimated \(hoursText(estimate.total.p50))–\(hoursText(estimate.total.p85)) h, now \(hoursText(actual)) h, \(where_)"
}

/// Hours with one decimal under 10 (dropped when whole), whole hours from 10.
func hoursText(_ seconds: TimeInterval) -> String {
    let h = seconds / 3_600
    if h >= 10 { return String(Int(h.rounded())) }
    let tenths = (h * 10).rounded()
    return tenths.truncatingRemainder(dividingBy: 10) == 0 ? String(Int(tenths / 10)) : String(tenths / 10)
}
