import Foundation

/// When each card leaves for the "in To Do" pill after Create, when the count goes up, and when the flow closes (CF-335).
/// Worked out once, before the cards leave, so the view changes its state once to send every card and a handful of times
/// to count them, whatever the number of cards. Times are in seconds from the moment the cards leave.
public struct CreateFlight: Equatable, Sendable {
    public struct Leg: Equatable, Sendable {
        public let ref: String
        /// When this card leaves.
        public let delay: Double
    }
    public struct Tick: Equatable, Sendable {
        public let at: Double
        /// How many cards the pill shows from then on.
        public let count: Int
    }

    /// Every card, in creation order.
    public let legs: [Leg]
    /// The count going up: at most one step per `tickGap`, the last one is every card.
    public let ticks: [Tick]
    /// When the flow closes.
    public let closeAfter: Double
    /// False with Reduce Motion: the cards are in To Do at once, with no movement.
    public let animated: Bool

    /// All cards have left by then, however many there are.
    public static let spread = 0.3
    /// The most time between two cards leaving, for a feature with few cards.
    public static let maxStep = 0.05
    /// From leaving to being counted in the pill.
    public static let flight = 0.3
    /// The count goes up at most this often, so with many cards the pill pulses a few times rather than once per card. Equal
    /// to `maxStep`, so with few cards each one is still counted as it lands.
    public static let tickGap = maxStep
    /// How long the full pill stays before the flow closes.
    public static let linger = 0.6

    public init(refs: [String], reduceMotion: Bool) {
        animated = !reduceMotion
        guard animated else {
            legs = refs.map { Leg(ref: $0, delay: 0) }
            ticks = refs.isEmpty ? [] : [Tick(at: 0, count: refs.count)]
            closeAfter = 0.4
            return
        }
        let step = refs.count > 1 ? min(Self.maxStep, Self.spread / Double(refs.count - 1)) : 0
        legs = refs.enumerated().map { Leg(ref: $1, delay: Double($0) * step) }
        var ticks: [Tick] = [], last = -Double.infinity
        for (i, leg) in legs.enumerated() {
            let lands = leg.delay + Self.flight
            if lands - last >= Self.tickGap - 1e-9 { ticks.append(Tick(at: lands, count: i + 1)); last = lands }
        }
        if let end = legs.last, ticks.last?.count != legs.count {
            ticks.append(Tick(at: max(end.delay + Self.flight, last + Self.tickGap), count: legs.count))
        }
        self.ticks = ticks
        closeAfter = (ticks.last?.at ?? 0) + Self.linger
    }

    /// When this card leaves; nil for a card that is not part of this Create.
    public func delay(_ ref: String) -> Double? { legs.first { $0.ref == ref }?.delay }
}
