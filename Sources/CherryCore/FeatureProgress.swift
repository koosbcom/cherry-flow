import Foundation

/// The named steps between the lock and the review, shown as a checklist while the helpers work.
public enum PlanStep: String, CaseIterable, Sendable { case research, cards, check, estimate }

/// One line of that checklist.
public struct PlanStepRow: Equatable, Sendable {
    public enum State: Equatable, Sendable { case pending, active, done, failed }
    public var step: PlanStep
    public var title: String
    public var state: State
    public init(step: PlanStep, title: String, state: State) { self.step = step; self.title = title; self.state = state }
}

/// The checklist for a draft. `current` is the step a helper is on, or was on last; without one the phase tells.
/// Steps before it are done and steps after it wait. It is active while someone works on it, failed after a problem,
/// and waits otherwise (stopped, or after a restart). A plan in review or created is done throughout.
public func planChecklist(phase: FeaturePhase, current: PlanStep?, working: Bool, failed: Bool, round: Int) -> [PlanStepRow] {
    let reached: PlanStep?
    switch phase {
    case .deliverable: reached = current
    case .review, .created: reached = working ? current : nil
    case .research: reached = current ?? .research
    case .cards: reached = current ?? .cards
    case .check: reached = current ?? .check
    }
    let all = PlanStep.allCases
    let at = reached.flatMap { all.firstIndex(of: $0) } ?? (phase == .review || phase == .created ? all.count : -1)
    return all.enumerated().map { i, step in
        let state: PlanStepRow.State
        if at < 0 || i > at { state = .pending }
        else if i < at { state = .done }
        else { state = working ? .active : failed ? .failed : .pending }
        return PlanStepRow(step: step, title: title(step, round: round), state: state)
    }
}

private func title(_ step: PlanStep, round: Int) -> String {
    switch step {
    case .research: coreText("Researching current practice", table: "Feature")
    case .cards: coreText("Writing the cards", table: "Feature")
    case .check: round > 0 ? coreText("Checking the plan (round %lld)", table: "Feature", round) : coreText("Checking the plan", table: "Feature")
    case .estimate: coreText("Estimating", table: "Feature")
    }
}

/// The estimate in one line for the review's footer: "Likely 6 h · 85% sure by 9 h · from 14 past cards".
public func estimateSentence(_ e: FeatureEstimate) -> String {
    // One key whose catalog forms vary by count; with no catalog (Linux, tests) the English singular is written here.
    let past = e.sample == 1 && CoreText.current == nil ? "from 1 past card" : coreText("from %lld past cards", table: "Feature", e.sample)
    var parts = [coreText("Likely %@ h", table: "Feature", shownHours(e.total.p50)),
                 coreText("85%% sure by %@ h", table: "Feature", shownHours(e.total.p85)),
                 past]
    if e.lowConfidence { parts.append(coreText("low confidence", table: "Feature")) }
    return parts.joined(separator: " · ")
}

/// The locale the app's Feature catalog names for numbers (`pt_BR` in pt-BR). Nil with no catalog or in English, where numbers
/// keep their old form (`8013`, `1.5`).
func shownNumberLocale() -> Locale? {
    let id = coreText("number-locale", table: "Feature")
    return id.wholeMatch(of: /[a-z]{2}_[A-Z]{2}/) == nil ? nil : Locale(identifier: id)
}

/// A count as the reader writes it: `8013`, or `8.013` in pt-BR.
func shownCount(_ n: Int) -> String {
    shownNumberLocale().map { n.formatted(.number.locale($0)) } ?? String(n)
}

/// `hoursText` with the reader's decimal separator, rounded exactly as before: `1.5`, or `1,5` in pt-BR.
func shownHours(_ seconds: TimeInterval) -> String {
    let text = hoursText(seconds)
    guard let separator = shownNumberLocale()?.decimalSeparator else { return text }
    return text.replacingOccurrences(of: ".", with: separator)
}

extension FeatureDraft {
    /// "Back to the deliverable" in the review: the draft is open again with every answer, and the plan and its estimate are dropped,
    /// since they were made from the old deliverable. The bumped revision stops any reply on the way. Refused before the lock and once created.
    @discardableResult public mutating func unlock(now: Date) -> Bool {
        guard locked, phase != .created else { return false }
        locked = false
        phase = .deliverable
        plan = nil
        verification = nil
        estimate = nil
        revision += 1
        touchedAt = now
        return true
    }
}
