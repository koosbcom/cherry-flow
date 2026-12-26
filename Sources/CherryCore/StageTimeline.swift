import Foundation

/// CF-589: one stage of a deliverable as a step of the left-to-right timeline on the Deliverables screen.
public struct TimelineStep: Equatable, Sendable {
    /// How the step is colored.
    public enum Tone: Equatable, Sendable { case waiting, running, needsYou, passed, failed }

    public var kind: StageKind
    /// Name and state, at most `timelineLabelMax` characters.
    public var short: String
    /// Environment, state, card, decision date and reason, one per line. What the tile opens.
    public var full: String
    public var tone: Tone
}

/// The longest short label of a timeline step.
public let timelineLabelMax = 24

/// The deliverable's stages in order, turned-off (skipped) ones left out. No stages, or all skipped, gives no steps.
public func stageTimeline(_ d: Deliverable, settings: ProjectSettings?) -> [TimelineStep] {
    d.stages.filter { $0.decided != .skipped }.map { timelineStep($0, in: d, settings: settings) }
}

private func timelineStep(_ s: Stage, in d: Deliverable, settings: ProjectSettings?) -> TimelineStep {
    let env = timelineEnvironment(s, settings: settings)
    let name: String = switch s.kind {
    case .local: coreText("Local", table: "Deliverables")
    case .dev: env
    case .prod: s.usesDefaultEnvironment(settings: settings) ? coreText("Production", table: "Deliverables") : env
    }
    let (tone, state, long) = timelineState(s, in: d)
    // The state is what matters at a glance: cut the name first.
    let room = timelineLabelMax - state.count - 3
    let short = room >= 4 ? "\(timelineName(name, max: room)) · \(state)" : timelineName(name, max: timelineLabelMax)

    var lines = [coreText("Environment: %@", table: "Deliverables", env), coreText("State: %@", table: "Deliverables", long)]
    if s.round > 1 { lines.append(coreText("Round: %@", table: "Deliverables", String(s.round))) }
    if let card = s.card { lines.append(coreText("Card: %@", table: "Deliverables", card)) }
    if let at = s.at, s.decided != nil {
        lines.append(coreText("Decided on: %@", table: "Deliverables", at.formatted(date: .abbreviated, time: .shortened)))
    }
    if let reason = s.reason?.trimmingCharacters(in: .whitespacesAndNewlines), !reason.isEmpty {
        lines.append(coreText("Reason: %@", table: "Deliverables", reason))
    }
    if !s.pins.isEmpty { lines.append(coreText("Pins: %@", table: "Deliverables", s.pins.joined(separator: ", "))) }
    return TimelineStep(kind: s.kind, short: short, full: lines.joined(separator: "\n"), tone: tone)
}

/// The name cut to `max` characters on a whole word; a single word too long for that is cut inside it, so the name
/// stays recognizable instead of becoming only "…".
private func timelineName(_ name: String, max: Int) -> String {
    let cut = shortLabel(name, max: max)
    guard cut == "…" else { return cut }
    return String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(max - 1)) + "…"
}

/// The environment the stage runs in, as he reads it.
private func timelineEnvironment(_ s: Stage, settings: ProjectSettings?) -> String {
    switch s.kind {
    case .local: return coreText("local", table: "Deliverables")
    case .dev: return s.environment.flatMap { $0.isEmpty ? nil : $0 } ?? "dev"
    case .prod:
        if let env = s.environment, !env.isEmpty, !(s.usesDefaultEnvironment(settings: settings) && env == "production") { return env }
        return coreText("production", table: "Deliverables")
    }
}

/// Tone, short state and long state of a stage that is not skipped.
private func timelineState(_ s: Stage, in d: Deliverable) -> (TimelineStep.Tone, String, String) {
    switch s.decided {
    case .approved: return (.passed, coreText("Approved", table: "Deliverables"), coreText("Approved", table: "Deliverables"))
    case .rejected: return (.failed, coreText("Rejected", table: "Deliverables"), coreText("Rejected", table: "Deliverables"))
    case .void: return (.waiting, coreText("Void", table: "Deliverables"), coreText("Void", table: "Deliverables"))
    case .skipped: return (.waiting, coreText("Skipped", table: "Deliverables"), coreText("Skipped", table: "Deliverables"))
    case nil: break
    }
    if d.approvedOnCard(s) { return (.passed, coreText("Approved", table: "Deliverables"), coreText("Approved on its card", table: "Deliverables")) }
    if let stuck = d.stuck, stuck.stage.kind == s.kind {
        switch stuck.trouble {
        case .question: return (.needsYou, coreText("Question", table: "Deliverables"), coreText("Has a question for you", table: "Deliverables"))
        case .pinsDiffer: return (.needsYou, coreText("Other code", table: "Deliverables"), coreText("Would ship other code", table: "Deliverables"))
        case .stopped: return (.failed, coreText("Stopped", table: "Deliverables"), coreText("Stopped", table: "Deliverables"))
        }
    }
    if d.awaiting?.kind == s.kind { return (.needsYou, coreText("Your turn", table: "Deliverables"), coreText("Waiting for you", table: "Deliverables")) }
    guard let card = s.card else { return (.waiting, coreText("Not planned", table: "Deliverables"), coreText("Not planned", table: "Deliverables")) }
    if d.cards[card]?.stage == .moving { return (.running, coreText("Running", table: "Deliverables"), coreText("Its card is at work", table: "Deliverables")) }
    return (.waiting, coreText("Waiting", table: "Deliverables"), coreText("Not ready yet", table: "Deliverables"))
}
