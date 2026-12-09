import Foundation

/// How far one card of a feature is.
public enum CardStage: String, Codable, Sendable {
    case done
    /// In Discarded, or archived before it was done. It does not count.
    case dropped
    case needsYou
    /// An agent works on it, or can start by itself.
    case moving
    /// Nothing happens until something else changes.
    case resting
}

/// A card as a deliverable remembers it.
public struct SeenCard: Codable, Equatable, Sendable {
    public var title: String
    public var shortLink: String
    public var stage: CardStage
    public var started: Bool
    public init(title: String, shortLink: String, stage: CardStage, started: Bool) { self.title = title; self.shortLink = shortLink; self.stage = stage; self.started = started }
}

public struct FeatureCard: Equatable, Identifiable, Sendable {
    public var id: String
    public var project: String
    public var feature: String?
    public var seen: SeenCard
}

/// Every card on the board with its feature. Works on the raw lists, because the snapshot leaves out older finished cards.
public func featureCards(_ lists: [TrelloList], dispatcher: DispatcherData, repos: Set<String>? = nil, features: [String: String] = [:]) -> [FeatureCard] {
    // A list Cherry Flow does not know still holds cards. They count as unfinished.
    let all = lists.map { (ListKind(listName: $0.name), $0.cards) }
    let finished = Set(all.filter { $0.0 == .done }.flatMap { $0.1.map(\.shortLink) }).union(dispatcher.cards.values.filter { $0.phase == .done }.map(\.shortLink))
    return all.flatMap { list, cards in
        cards.map { c in
            let (project, title) = parseTitle(c.name), phase = dispatcher.cards[c.id]?.phase
            let served = repos.map { r in repoLine(c.desc).map(r.contains) ?? false } ?? true
            let stage: CardStage = switch list {
            case nil: .resting
            case .done: .done
            case .discarded: .dropped
            case .needsYou: .needsYou
            case .backlog: .resting
            case .toDo, .ready, .building, .verifying:
                if let phase { [.starting, .building, .ci, .verifying, .deciding, .waiting].contains(phase) ? .moving : .resting }
                else { served && (list == .ready || (list == .toDo && dependencies(c.desc).allSatisfy(finished.contains))) ? .moving : .resting }
            }
            let started = phase != nil || list.map { [.building, .verifying, .needsYou, .done].contains($0) } ?? false
            return FeatureCard(id: c.id, project: project, feature: feature(of: c, title: title, features), seen: SeenCard(title: title, shortLink: c.shortLink, stage: stage, started: started))
        }
    }
}

/// What was set by hand wins over Trello, also when that is nothing.
func feature(of card: TrelloCard, title: String, _ byHand: [String: String]) -> String? {
    if let set = byHand[card.id] { return set.isEmpty ? nil : set }
    return topic(desc: card.desc, labels: card.labels, title: title)
}

extension [FeatureCard] {
    public func of(project: String, feature: String) -> [FeatureCard] { filter { c in same(c.project, project) && c.feature.map { same($0, feature) } == true } }
    /// Every feature in a project, as it was written first.
    public func features(project: String) -> [String] {
        var found: [String] = []
        for f in filter({ same($0.project, project) }).compactMap(\.feature) where !found.contains(where: { same($0, f) }) { found.append(f) }
        return found.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }
}

private func same(_ a: String, _ b: String) -> Bool { a.trimmingCharacters(in: .whitespaces).lowercased() == b.trimmingCharacters(in: .whitespaces).lowercased() }

public enum DeliverableStatus: String, CaseIterable, Sendable {
    case planned = "Planned", inProgress = "In progress", waitingForYou = "Waiting for you", rollingOut = "Rolling out", ready = "Ready to try", accepted = "Accepted"
}

public struct Deliverable: Codable, Equatable, Identifiable, Sendable {
    /// What he found wrong, the cards there were at that moment, and the fix card a helper wrote.
    public struct Complaint: Codable, Equatable, Sendable { public var text: String; public var cards: Set<String>; public var fix: String? }
    /// A helper at work, so that it can be followed after a restart.
    public struct Job: Codable, Equatable, Sendable {
        public enum Kind: String, Codable, Sendable { case finish, fix }
        public var kind: Kind
        public var thread: String
        public init(kind: Kind, thread: String) { self.kind = kind; self.thread = thread }
    }
    public var id: String
    public var project: String
    public var feature: String
    public var name: String
    /// What the user will be able to do.
    public var promise: String
    public var steps: String
    public var link: String
    /// Card id of the production rollout.
    public var rollout: String?
    /// Names of the fields a helper filled in and nobody confirmed.
    public var suggested: Set<String> = []
    public var cards: [String: SeenCard] = [:]
    public var complaint: Complaint?
    public var acceptedAt: Date?
    public var job: Job?
    /// A helper was asked to complete it since it became ready.
    public var finishTried = false
    public var scenarios: [AcceptanceScenario] = []
    public var runsIn: RunsIn?
    public var outOfScope: [String] = []
    public var estimate: FeatureEstimate?
    public var plannedAt: Date?
    fileprivate var announced = false
    /// The cards there were when it was last ready or accepted.
    fileprivate var settled: Set<String>?

    public init(id: String = UUID().uuidString, project: String, feature: String, name: String, promise: String = "", steps: String = "", link: String = "", rollout: String? = nil) {
        self.id = id; self.project = project; self.feature = feature; self.name = name; self.promise = promise; self.steps = steps; self.link = link; self.rollout = rollout
    }

    public init(draft: DeliverableDraft, project: String, rollout: String?, estimate: FeatureEstimate?, at: Date) {
        self.init(project: project, feature: draft.feature, name: draft.name)
    }
    public func elapsed(now: Date, events: [PhaseEvent]) -> Elapsed? { nil }
    public func estimateLine(now: Date, events: [PhaseEvent]) -> String? { nil }
    public func calibrationSample(dispatcher: DispatcherData) -> CalibrationSample? { nil }

    private var counted: [String: SeenCard] { cards.filter { $0.value.stage != .dropped } }
    private var rolledOut: Bool { rollout.flatMap { counted[$0] }?.stage == .done }
    private var awaitsFix: Bool { complaint.map { c in !counted.keys.contains { !c.cards.contains($0) } } ?? false }

    /// Worked out from the cards. Only his own answers are stored.
    public var status: DeliverableStatus {
        if acceptedAt != nil { return .accepted }
        if awaitsFix { return .inProgress }
        let all = counted, open = all.filter { $0.value.stage != .done }
        if !all.isEmpty, open.isEmpty { return rolledOut ? .ready : .inProgress }
        if open.values.contains(where: { $0.stage == .needsYou }), !open.values.contains(where: { $0.stage == .moving }) { return .waitingForYou }
        if !all.values.contains(where: \.started) { return .planned }
        if open.count == 1, let rollout, open[rollout] != nil { return .rollingOut }
        return .inProgress
    }

    public var progress: (done: Int, all: Int, needYou: Int) {
        let all = counted.values
        return (all.filter { $0.stage == .done }.count, all.count, all.filter { $0.stage == .needsYou }.count)
    }

    /// What he should know beside the status.
    public var hints: [String] {
        var found: [String] = []
        let grown = settled.map { before in counted.keys.filter { !before.contains($0) }.count } ?? 0
        func cards(_ n: Int) -> String { n == 1 ? "1 new card" : "\(n) new cards" }
        if acceptedAt != nil { return grown > 0 ? ["\(cards(grown)) since you accepted it"] : [] }
        if awaitsFix { found.append("Waiting for a fix card with the feature \(feature)") }
        else if grown > 0, status != .ready { found.append("\(cards(grown)) since it was ready") }
        if self.cards.isEmpty { found.append("No card has the feature \(feature) yet") }
        else if rollout == nil { found.append("Choose the production rollout card, or it can never be ready") }
        else if rollout.flatMap({ counted[$0] }) == nil { found.append("The rollout card was dropped or has another feature. Choose another one") }
        return found
    }

    /// Only a web address. A helper may have written it.
    public var url: URL? { webAddress(link) }

    /// Fills in what is missing, and never replaces what is there.
    public mutating func complete(_ s: DeliverableSuggestion) {
        func fill(_ field: WritableKeyPath<Deliverable, String>, _ value: String?, _ name: String) {
            guard let value, self[keyPath: field].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            self[keyPath: field] = value; suggested.insert(name)
        }
        fill(\.name, s.name, "name"); fill(\.promise, s.promise, "promise"); fill(\.steps, s.steps, "steps"); fill(\.link, s.link, "link")
        if rollout == nil, let card = s.rollout { rollout = card; suggested.insert("rollout") }
    }

    fileprivate mutating func follow(_ board: [FeatureCard], _ dispatcher: DispatcherData) {
        let here = Set(board.map(\.id))
        var next: [String: SeenCard] = [:]
        for (id, old) in cards where !here.contains(id) { // archived
            var c = old
            if c.stage != .done { c.stage = dispatcher.cards[id]?.phase == .done ? .done : .dropped }
            next[id] = c
        }
        for c in board.of(project: project, feature: feature) { next[c.id] = c.seen }
        cards = next
    }
    fileprivate mutating func settle() { announced = true; settled = Set(counted.keys) }
}

public struct Elapsed: Equatable, Sendable { public var total, agents, you: TimeInterval }
public struct CalibrationSample: Equatable, Sendable {
    public var repo: String; public var estimated, actual: TimeInterval
    public init(repo: String, estimated: TimeInterval, actual: TimeInterval) { self.repo = repo; self.estimated = estimated; self.actual = actual }
}

func webAddress(_ text: String) -> URL? {
    guard let url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)), ["http", "https"].contains(url.scheme?.lowercased()), url.host?.isEmpty == false else { return nil }
    return url
}

/// Everything about deliverables on one board.
public struct DeliverableBook: Codable, Equatable, Sendable {
    public private(set) var deliverables: [Deliverable] = []
    /// Set by hand, by card id. "" means none.
    public private(set) var features: [String: String] = [:]
    public init() {}

    /// Nil goes back to what Trello says.
    public mutating func setFeature(_ feature: String?, card: String) { features[card] = feature?.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// Adds or replaces it. False if the feature already has another one.
    public mutating func save(_ d: Deliverable, board: [FeatureCard], dispatcher: DispatcherData) -> Bool {
        guard !deliverables.contains(where: { $0.id != d.id && same($0.project, d.project) && same($0.feature, d.feature) }) else { return false }
        var d = d
        if let old = deliverables.first(where: { $0.id == d.id }), !same(old.feature, d.feature) || !same(old.project, d.project) { d.cards = [:]; d.settled = nil; d.announced = false }
        d.follow(board, dispatcher)
        if let i = deliverables.firstIndex(where: { $0.id == d.id }) { deliverables[i] = d } else {
            if d.status == .ready { d.settle() } // it was complete before it was described
            deliverables.append(d)
        }
        return true
    }
    public mutating func remove(_ id: String) { deliverables.removeAll { $0.id == id } }

    /// Takes in what the board shows now, and returns those that just became ready.
    public mutating func look(_ board: [FeatureCard], dispatcher: DispatcherData) -> [Deliverable] {
        var found: [Deliverable] = []
        for i in deliverables.indices {
            deliverables[i].follow(board, dispatcher)
            switch deliverables[i].status {
            case .ready:
                if !deliverables[i].announced { deliverables[i].complaint = nil; deliverables[i].settle(); found.append(deliverables[i]) }
            case .accepted: break
            default: deliverables[i].announced = false; deliverables[i].finishTried = false
            }
        }
        return found
    }

    public mutating func accept(_ id: String, now: Date) { change(id) { d in if d.status == .ready { d.settle(); d.acceptedAt = now } } }
    public mutating func reopen(_ id: String) { change(id) { $0.acceptedAt = nil } }
    @discardableResult public mutating func complain(_ id: String, _ text: String) -> Bool {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var saved = false
        change(id) { d in
            guard !text.isEmpty, d.status == .ready || d.status == .accepted else { return }
            saved = true
            d.acceptedAt = nil
            d.complaint = .init(text: text, cards: Set(d.cards.filter { $0.value.stage != .dropped }.keys))
        }
        return saved
    }
    public mutating func change(_ id: String, _ edit: (inout Deliverable) -> Void) { if let i = deliverables.firstIndex(where: { $0.id == id }) { edit(&deliverables[i]) } }
}
