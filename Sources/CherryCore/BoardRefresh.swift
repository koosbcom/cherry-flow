import Foundation
import protocol Observation.Observable
import struct Observation.ObservationRegistrar

/// Keep freshness available to callers without invalidating the UI after a healthy, equivalent read.
public final class BoardSource<Value: Equatable>: Observable {
    private let observation = ObservationRegistrar()
    private var current = Source<Value>()

    public init() {}

    public var state: Source<Value> {
        get {
            observation.access(self, keyPath: \.state)
            return current
        }
        set {
            let sameValue = newValue.value == current.value
            if sameValue, newValue.problem == current.problem,
               newValue.problem == nil || newValue.lastGood == current.lastGood {
                current.lastGood = newValue.lastGood
            } else {
                observation.withMutation(of: self, keyPath: \.state) {
                    current = Source(value: sameValue ? current.value : newValue.value, lastGood: newValue.lastGood, problem: newValue.problem)
                }
            }
        }
    }
}

public struct BoardRefreshInputs: Equatable, Sendable {
    public var lists: [TrelloList]
    public var dispatcher: DispatcherData
    public var activity: T3Activity?
    public var comments: [String: [TrelloComment]]
    public var unread: Set<String>
    public var repos: Set<String>?
    public var features: [String: String]
    public var resolved: Set<String>
    public var verdicts: [String: String]

    public init(lists: [TrelloList], dispatcher: DispatcherData, activity: T3Activity?, comments: [String: [TrelloComment]],
                unread: Set<String>, repos: Set<String>?, features: [String: String], resolved: Set<String>, verdicts: [String: String]) {
        self.lists = lists
        self.dispatcher = dispatcher
        self.activity = activity
        self.comments = comments
        self.unread = unread
        self.repos = repos
        self.features = features
        self.resolved = resolved
        self.verdicts = verdicts
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.lists == rhs.lists && lhs.dispatcher == rhs.dispatcher && lhs.activity == rhs.activity
            && lhs.unread == rhs.unread && lhs.repos == rhs.repos && lhs.features == rhs.features
            && lhs.resolved == rhs.resolved && lhs.verdicts == rhs.verdicts
            && lhs.comments == rhs.comments
            // Answers can depend on the comment ID even when the text and date match.
            && lhs.comments.allSatisfy { key, comments in
                comments.lazy.map(\.id).elementsEqual((rhs.comments[key] ?? []).lazy.map(\.id))
            }
    }
}

public struct BoardPresentation: Sendable {
    public let snapshot: BoardSnapshot
    public let cycles: [String: CycleTime]
    public let reviewLoad: [RepoReviews]
    public let failedReviews: [String: FailedReview]
}

struct BoardRefreshClock: Sendable {
    let now: Date
    private(set) var nextChange = Date.distantFuture

    mutating func changes(at date: Date) {
        if date > now { nextChange = min(nextChange, date) }
    }

    mutating func changes(after date: Date) {
        changes(at: Date(timeIntervalSinceReferenceDate: date.timeIntervalSinceReferenceDate.nextUp))
    }
}

/// Reuse the current generation while its inputs and time-dependent results still hold.
public struct BoardRefresh: Sendable {
    private struct Generation: Sendable {
        let inputs: BoardRefreshInputs
        let clock: BoardRefreshClock
    }

    private var generation: Generation?

    public init() {}

    public mutating func refresh(_ inputs: BoardRefreshInputs, now: Date) -> BoardPresentation? {
        if let generation, now >= generation.clock.now, now < generation.clock.nextChange, inputs == generation.inputs {
            return nil
        }
        var clock = BoardRefreshClock(now: now)
        let data = inputs.dispatcher
        let snapshot = buildSnapshot(trello: inputs.lists, dispatcher: data, t3: inputs.activity, comments: inputs.comments,
                                     unread: inputs.unread, repos: inputs.repos, features: inputs.features, resolvedCards: inputs.resolved, clock: &clock)
        for event in data.events where event.to == .done {
            clock.changes(at: event.at)
            clock.changes(after: event.at.addingTimeInterval(cycleTimeWindow))
        }
        for card in data.cards.values where card.repo != nil {
            clock.changes(after: (card.doneAt ?? .distantPast).addingTimeInterval(reviewLoadWindow))
        }
        var cycles: [String: CycleTime] = [:]
        cycles[""] = cycleTime(data.events, only: nil, now: now)
        for project in snapshot.projects {
            cycles[project] = cycleTime(data.events, only: snapshot.links(project: project), now: now)
        }
        let load = reviewsPerTask(cards: data.cards, events: data.events, since: now.addingTimeInterval(-reviewLoadWindow))
            .map { RepoReviews(repo: $0.repo, tasks: $0.tasks, reviews: $0.reviews) }
        var failed: [String: FailedReview] = [:]
        for decision in snapshot.decisions where decision.kind == .reviewFailed {
            if let id = decision.card?.id, let ask = decision.ask {
                failed[id] = failedReview(ask: ask, comments: inputs.comments[id] ?? [], full: data.cards[id]?.verifier.flatMap { inputs.verdicts[$0] })
            }
        }
        generation = Generation(inputs: inputs, clock: clock)
        return BoardPresentation(snapshot: snapshot, cycles: cycles, reviewLoad: load, failedReviews: failed)
    }
}

private let reviewLoadWindow: TimeInterval = 14 * 86_400

/// Deliverables use all cards, including finished cards that have aged out of the snapshot.
public struct BoardFeatureRefresh: Sendable {
    private struct Inputs: Equatable, Sendable {
        let lists: [TrelloList]
        let states: [String: CardState]
        let repos: Set<String>?
        let features: [String: String]
    }

    private var previous: Inputs?

    public init() {}

    public mutating func refresh(lists: [TrelloList], dispatcher: DispatcherData, repos: Set<String>?, features: [String: String]) -> [FeatureCard]? {
        let inputs = Inputs(lists: lists, states: dispatcher.cards, repos: repos, features: features)
        guard previous != inputs else { return nil }
        previous = inputs
        return featureCards(lists, dispatcher: dispatcher, repos: repos, features: features)
    }
}
