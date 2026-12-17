import Foundation

// Port of the Node dispatcher's lib/providers.mjs. When a provider runs out of usage, its work moves to another one.
// Without fallback settings every function here leaves things as they were.

public enum ProviderRole: String, CaseIterable, Sendable { case builder, verifier, decider }

/// The `fallback` settings: who takes over, per role, and how long a reset is worth waiting for.
public struct FallbackSettings: Equatable, Sendable {
    public var waitMinutes: Int
    public var builder: [T3Pick]
    public var verifier: [T3Pick]
    public var decider: [T3Pick]
    public init(waitMinutes: Int = 15, builder: [T3Pick] = [], verifier: [T3Pick] = [], decider: [T3Pick] = []) {
        self.waitMinutes = waitMinutes; self.builder = builder; self.verifier = verifier; self.decider = decider
    }
    public subscript(role: ProviderRole) -> [T3Pick] {
        switch role { case .builder: builder; case .verifier: verifier; case .decider: decider }
    }
}

/// A repo's (or a card's frozen) picks per role. A card's own `fallbacks` win over the global settings.
public struct ProviderRoles: Equatable, Sendable {
    public var builder: T3Pick
    public var verifier: T3Pick
    public var decider: T3Pick?
    public var fallbacks: FallbackSettings?
    public init(builder: T3Pick, verifier: T3Pick, decider: T3Pick? = nil, fallbacks: FallbackSettings? = nil) {
        self.builder = builder; self.verifier = verifier; self.decider = decider; self.fallbacks = fallbacks
    }
    public subscript(role: ProviderRole) -> T3Pick? {
        switch role { case .builder: builder; case .verifier: verifier; case .decider: decider }
    }
}

/// When a reset nobody knows was first seen on a thread, so the wait for it ends.
public struct LimitMemory: Codable, Equatable, Sendable {
    public var thread: String
    public var until: Date
}

/// What the providers keep for one card: its builder thread, who wrote its code, and an unknown reset it waits for.
public struct ProviderCard: Equatable, Sendable {
    public var builder: String
    public var authors: [String]?
    public var limit: LimitMemory?
    public init(builder: String, authors: [String]? = nil, limit: LimitMemory? = nil) {
        self.builder = builder; self.authors = authors; self.limit = limit
    }
}

/// A thread stopped because its provider ran out. `back`: the reset has passed and T3 had two minutes to resume it.
public struct ProviderHit: Equatable, Sendable {
    public var until: Date
    public var back: Bool
}

public struct DispatcherProviders: Sendable {
    /// Only clear wording counts: "context limit" or "time limit" say nothing about the provider.
    public static let ranOutPattern = #"usage limit|hit your limit|quota|resource.?exhausted|out of credits"#
    /// The providers T3 runs.
    public static let providers = ["claudeAgent", "codex", "antigravity"]
    static let unknownReset: TimeInterval = 60 * 60

    public let fallback: FallbackSettings?
    public let t3: any T3Threads
    public let clock: any Clock
    /// Provider -> until when it is out of usage.
    public var depleted: [String: Date]

    public init(fallback: FallbackSettings?, t3: any T3Threads, clock: any Clock, depleted: [String: Date] = [:]) {
        self.fallback = fallback; self.t3 = t3; self.clock = clock; self.depleted = depleted
    }

    public var on: Bool { fallback != nil }

    public func isOut(_ provider: String) -> Bool { (depleted[provider] ?? .distantPast) > clock.now }

    /// The repo's own choice first, then the fallbacks, one per provider.
    public func choices(_ role: ProviderRole, _ rc: ProviderRoles) -> [T3Pick] {
        var out: [T3Pick] = []
        for c in [rc[role]].compactMap({ $0 }) + ((rc.fallbacks ?? fallback)?[role] ?? []) where !out.contains(where: { $0.provider == c.provider }) {
            out.append(c)
        }
        return out
    }

    /// The first choice that can work and is not banned. Nil when there is none.
    public func pick(_ role: ProviderRole, _ rc: ProviderRoles, banned: [String] = []) -> T3Pick? {
        choices(role, rc).first { !isOut($0.provider) && !banned.contains($0.provider) }
    }

    /// Nil unless this thread stopped because its provider ran out.
    public func ranOut(_ thread: String, _ st: T3Status, memory: inout LimitMemory?) async -> ProviderHit? {
        guard fallback != nil else { return nil }
        let error: String
        switch st {
        case .failed(let e): error = e
        case .limit: error = ""
        default: return nil
        }
        let listed = (try? await t3.limits())?.first { $0.thread == thread }
        if listed == nil, st != .limit, !JSRegex(Self.ranOutPattern, "i").test(error) { return nil }
        let until: Date
        if let reset = listed?.resetAt { until = reset } else {
            if memory?.thread != thread { memory = LimitMemory(thread: thread, until: clock.now.addingTimeInterval(Self.unknownReset)) }
            until = memory!.until
        }
        return ProviderHit(until: until, back: clock.now.timeIntervalSince(until) >= 2 * 60)
    }

    public mutating func mark(_ provider: String, until: Date) { depleted[provider] = until }

    /// The reset is close enough to wait for.
    public func soon(_ until: Date) -> Bool {
        until.timeIntervalSince(clock.now) <= Double((fallback?.waitMinutes ?? 15) * 60)
    }

    /// Who wrote code on this card. Cards from before this feature ask T3 who their builder is.
    public func authors(_ card: inout ProviderCard) async throws -> [String] {
        if card.authors == nil { card.authors = [try await t3.models(card.builder).provider] }
        return card.authors!
    }

    /// A provider never reviews code it wrote. A card that was never switched keeps the repo's reviewer while that one can work.
    public func reviewer(_ card: inout ProviderCard, _ rc: ProviderRoles) async throws -> T3Pick? {
        if fallback == nil || (card.authors == nil && !isOut(rc.verifier.provider)) { return rc.verifier }
        return pick(.verifier, rc, banned: try await authors(&card))
    }

    /// The next builder for a card, such that somebody is left to review it.
    public func nextBuilder(_ card: inout ProviderCard, _ rc: ProviderRoles, current: String) async throws -> T3Pick? {
        let wrote = try await authors(&card)
        let reviewers = choices(.verifier, rc)
        return choices(.builder, rc).first { c in
            c.provider != current && !isOut(c.provider) && reviewers.contains { $0.provider != c.provider && !wrote.contains($0.provider) }
        }
    }
}
