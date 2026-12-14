import Foundation

// Step 8, Part E (R170–R177): a deliverable comes in up to three stages, chosen per feature from the project's defaults. Each
// stage runs on a stage card and waits for Sergio's approval before the next one starts. Agents only ever bring a stage to
// "waiting for him"; approving and rejecting are his actions in the app.

public enum StageKind: String, Codable, CaseIterable, Sendable { case local, dev, prod }

/// One stage as the feature's interview settled it.
public struct StageChoice: Codable, Equatable, Sendable {
    public var kind: StageKind
    public var on: Bool
    /// Why it is off. Turning a stage off needs one.
    public var reason: String?
    /// The environment's name, such as "staging": dev and prod only.
    public var environment: String?
    public init(kind: StageKind, on: Bool, reason: String? = nil, environment: String? = nil) {
        self.kind = kind; self.on = on; self.reason = reason; self.environment = environment
    }
}

/// A project's defaults, set once in Settings.
public struct ProjectSettings: Codable, Equatable, Sendable {
    public var stages: Set<StageKind>
    public var devName: String?, devURL: String?, prodName: String?, prodURL: String?
    /// The GitHub owner of the vault's repo, when not the owner of most of the project's repos.
    public var vaultOwner: String?
    /// Step 9: vault folder, graphify, model overrides, WIP, nudge urgency. Nil: all defaults.
    public var step9: ProjectStep9?
    public init(stages: Set<StageKind>, devName: String? = nil, devURL: String? = nil, prodName: String? = nil, prodURL: String? = nil, vaultOwner: String? = nil) {
        self.stages = stages; self.devName = devName; self.devURL = devURL; self.prodName = prodName; self.prodURL = prodURL; self.vaultOwner = vaultOwner
    }
}

/// `projects.json` in Application Support.
public struct ProjectBook: Codable, Equatable, Sendable {
    public var projects: [String: ProjectSettings] = [:]
    public init() {}
}

/// The three stages in order, on as the project's defaults say. No settings: production only, as before step 8.
public func defaultStageChoices(_ s: ProjectSettings?) -> [StageChoice] {
    let on = s?.stages ?? [.prod]
    return [StageChoice(kind: .local, on: on.contains(.local)),
            StageChoice(kind: .dev, on: on.contains(.dev), environment: s?.devName ?? "dev"),
            StageChoice(kind: .prod, on: on.contains(.prod), environment: s?.prodName ?? "production")]
}

/// The stages an answer names ("local and production", "staging, prod"), read against the current choices. A stage that was on
/// and is now off gets the typed reason, or one saying where it was dropped.
public func stageChoices(from answer: String, current: [StageChoice], typedReason: String?) -> [StageChoice] {
    let text = answer.lowercased()
    let words = Set(text.split { !$0.isLetter && !$0.isNumber }.map(String.init))
    func named(_ c: StageChoice) -> Bool {
        let env = c.environment?.lowercased().trimmingCharacters(in: .whitespaces)
        switch c.kind {
        case .local: return words.contains("local") || words.contains("locally")
        case .dev: return words.contains("dev") || words.contains("staging") || env.map { !$0.isEmpty && text.contains($0) } == true
        case .prod: return words.contains("prod") || words.contains("production") || words.contains("live") || env.map { !$0.isEmpty && text.contains($0) } == true
        }
    }
    let reason = typedReason?.trimmingCharacters(in: .whitespacesAndNewlines)
    return current.map { c in
        var c = c
        let was = c.on
        c.on = named(c)
        c.reason = c.on ? nil : was ? (reason.flatMap { $0.isEmpty ? nil : $0 } ?? "Dropped in the interview: \(answer)") : c.reason
        return c
    }
}

/// "local, dev (staging), prod (production)", then the stages that are off with why.
public func stagesText(_ stages: [StageChoice]) -> String {
    // The environment only when it says more than the stage ("dev (dev)" says nothing twice).
    func name(_ c: StageChoice) -> String {
        guard let env = c.environment, env.lowercased() != c.kind.rawValue else { return c.kind.rawValue }
        return "\(c.kind.rawValue) (\(env))"
    }
    // A stage that is off is named on its own; only a reason he gave is added.
    let on = stages.filter(\.on).map(name), off = stages.filter { !$0.on }.map { c in c.reason.map { "\(name(c)): \($0)" } ?? name(c) }
    return (on.isEmpty ? "none" : on.joined(separator: ", ")) + (off.isEmpty ? "" : " · off: " + off.joined(separator: "; "))
}

/// `feature/saved-cart-eu` for "Saved cart / EU".
public func featureBranch(_ feature: String) -> String {
    let slug = feature.lowercased().map { $0.isLetter || $0.isNumber ? String($0) : "-" }.joined().split(separator: "-").joined(separator: "-")
    return "feature/" + (slug.isEmpty ? "feature" : slug)
}

extension FeatureDraft {
    /// A toggle on the deliverable panel. Turning a stage off needs a one-line reason; refused (false) without one, once locked,
    /// or for a draft from before step 8.
    @discardableResult public mutating func setStage(_ kind: StageKind, on: Bool, reason: String?, now: Date) -> Bool {
        let why = reason?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !locked, var stages = deliverable.stages, let i = stages.firstIndex(where: { $0.kind == kind }), on || !why.isEmpty else { return false }
        stages[i].on = on; stages[i].reason = on ? nil : why
        deliverable.stages = stages
        revision += 1; touchedAt = now
        return true
    }
}

// MARK: On the deliverable

/// What he decided about a stage. Undecided stages follow their card.
public enum StageDecision: String, Codable, Sendable { case approved, rejected, void, skipped }

public struct Stage: Codable, Equatable, Sendable {
    public var kind: StageKind
    public var environment: String?
    /// Its stage card. Nil while skipped.
    public var card: String?
    public var round: Int
    public var decided: StageDecision?
    /// `owner/repo@sha` the stage ran, recorded when he approves.
    public var pins: [String]
    public var link: String?
    public var at: Date?
    public var reason: String?
    /// Step 13: the stage agent's note (link, needs, steps, pins) as it was when the stage passed, so How to open it outlives the card.
    public var note: String?
    /// Step 13: he chose to ship other commits than the approved ones, with this reason.
    public var shipReason: String?
    public var shipPins: [String]?
    public init(kind: StageKind, environment: String? = nil, card: String? = nil, round: Int = 1, decided: StageDecision? = nil,
                pins: [String] = [], link: String? = nil, at: Date? = nil, reason: String? = nil) {
        self.kind = kind; self.environment = environment; self.card = card; self.round = round; self.decided = decided
        self.pins = pins; self.link = link; self.at = at; self.reason = reason
    }
}

/// His answer to a stage card's question, as the dispatcher reads it. The prod stage deploys exactly these pins.
public func stageApprovalAnswer(pins: [String]) -> String { pins.isEmpty ? "approve" : "approve\nApproved pins:\n" + pins.joined(separator: "\n") }
public func stageRejectAnswer(_ text: String) -> String {
    "reject: " + text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: " ")
}
/// `Pinned: owner/repo@sha` lines of a stage card's note.
public func pinsIn(_ note: String) -> [String] {
    note.split(whereSeparator: \.isNewline).compactMap { l in
        l.firstMatch(of: /^\s*[-*]?\s*Pinned:\s*(\S+@[0-9a-fA-F]{7,40})\s*$/).map { String($0.1) }
    }
}
public func stageLinkIn(_ note: String) -> String? {
    note.split(whereSeparator: \.isNewline).lazy.compactMap { $0.firstMatch(of: /^\s*Link:\s*(\S+)\s*$/).map { String($0.1) } }.first
}
