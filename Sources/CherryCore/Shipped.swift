import Foundation

// Step 13 (2026-12-14): approving, rejecting and closing a deliverable happen on its page. A passed stage keeps its note so
// How to open it outlives the card; prod is approved only with the commits it ran; "pins differ" is his choice between testing
// again from local and shipping anyway with a reason; an accepted deliverable is shipped and leaves the active list.

/// A stage note: the dispatcher posts the stage agent's CARD NOTE as `Builder | …`, with a `Link:` or `Pinned:` line.
public func isStageNote(_ text: String) -> Bool {
    let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
    return !t.isEmpty && !t.hasPrefix("Dispatcher") && (t.range(of: "(?m)^\\s*(Builder \\| )?(Link|Pinned):", options: .regularExpression) != nil)
}

/// One stage's How to open it: the note it ran with, the stage, and whether he approved it on its card (so no pins were recorded).
public struct OpenNote: Equatable, Sendable {
    public var stage: Stage
    public var note: StageNote
    public var approvedOnCard: Bool
    /// "Runs cherry-flow@abc1234", or why there are no pins.
    public var pinsLine: String {
        let pins = stage.decided == .approved && !stage.pins.isEmpty ? stage.pins : approvedOnCard ? [] : note.pins
        if pins.isEmpty {
            return approvedOnCard
                ? coreText("Pins not recorded: approved on its card", table: "Deliverables")
                : coreText("Pins not recorded", table: "Deliverables")
        }
        return coreText("Runs %@", table: "Deliverables", shortPins(pins))
    }
}

extension Deliverable {
    /// Shipped: accepted, so out of the active list.
    public var shipped: Bool { status == .accepted }

    /// Stages that passed with a kept note, the last one first (prod, then dev, then local).
    public var howToOpen: [OpenNote] {
        stages.reversed().compactMap { s in
            guard s.decided != .skipped, passed(s), let text = s.note else { return nil }
            return OpenNote(stage: s, note: parseStageNote(text), approvedOnCard: approvedOnCard(s))
        }
    }

    /// Stage cards that passed and have no kept note yet, for the app to read their comments.
    public var stagesWithoutNote: [String] {
        stages.filter { $0.decided != .skipped && $0.note == nil && passed($0) }.compactMap(\.card)
    }
}

extension DeliverableBook {
    /// Keeps the stage note of a passed stage, once.
    public mutating func keepNote(_ id: String, card: String, text: String) {
        guard isStageNote(text) else { return }
        change(id) { d in
            guard let i = d.stages.firstIndex(where: { $0.card == card }), d.stages[i].note == nil, d.passed(d.stages[i]) else { return }
            d.stages[i].note = text
        }
    }

    /// He chose to ship other commits than the approved ones on the stage asking him about pins.
    public mutating func shipAnyway(_ id: String, reason: String, pins: [String], now: Date) {
        change(id) { d in
            guard let s = d.stuck, s.trouble == .pinsDiffer, let i = d.stages.firstIndex(where: { $0.kind == s.stage.kind }) else { return }
            d.stages[i].shipReason = reason; d.stages[i].shipPins = pins; d.stages[i].at = now
        }
    }

    /// The deliverable whose stage card waits for him (approval or pins), from the card's id.
    public func waitingStage(card: String) -> Deliverable? {
        deliverables.first { d in
            guard let s = d.stages.first(where: { $0.card == card }), !d.passed(s) else { return false }
            return d.awaiting?.card == card || (d.stuck.map { $0.stage.card == card && $0.trouble == .pinsDiffer } ?? false)
        }
    }
}

/// Nil when this approval may go; prod always names the commits it ran.
public func prodApprovalProblem(_ kind: StageKind, pins: [String]) -> String? {
    guard kind == .prod, pins.isEmpty else { return nil }
    return coreText("The prod stage note has no Pinned lines, so there is nothing to approve: the record would not say which code went to production. Move its card to Ready to run the stage again.", table: "AppMessages")
}

/// "production at cherry-flow@abc1234", or that the pins were not recorded.
public func acceptedText(_ d: Deliverable, settings: ProjectSettings? = nil) -> String {
    guard let last = d.stages.last(where: { $0.decided != .skipped }) else {
        return d.place == "production" ? coreText("production", table: "Deliverables") : d.place
    }
    let place: String = switch last.kind {
    case .local: coreText("local", table: "Deliverables")
    case .dev: last.environment ?? "dev"
    case .prod:
        if let env = last.environment, !env.isEmpty, !(last.usesDefaultEnvironment(settings: settings) && env == "production") { env }
        else { coreText("production", table: "Deliverables") }
    }
    if last.decided == .approved, !last.pins.isEmpty {
        return coreText("%@ at %@", table: "Deliverables", place, shortPins(last.pins))
    }
    return d.approvedOnCard(last)
        ? coreText("%@ at pins not recorded (approved on its card)", table: "Deliverables", place)
        : coreText("%@ at pins not recorded", table: "Deliverables", place)
}

/// R163-style line in the decisions log when a deliverable is accepted.
public func acceptEvent(_ d: Deliverable, at: Date, settings: ProjectSettings? = nil) -> VaultEvent {
    let round = d.stages.first?.round ?? 1, id = "accept/\(d.id)/\(round)"
    return VaultEvent(id: id, project: d.project, message: "\(d.feature): deliverable accepted",
                      changes: [.log(line: decisionLine(at: at, card: d.feature, what: "deliverable accepted", text: acceptedText(d, settings: settings), id: id), id: id)], at: at)
}

// MARK: Pins differ

/// What the dispatcher said when prod would ship other commits than he approved.
public struct PinsDiffer: Equatable, Sendable {
    public var approved: [String]
    public var would: [String]
    /// The agent stopped before deploying anything.
    public var blocked: Bool
}

/// The latest pins question among a card's comments.
public func pinsDifferIn(_ comments: [String]) -> PinsDiffer? {
    guard let text = comments.last(where: { $0.contains("Prod would ship code you didn't approve") }) else { return nil }
    func pins(_ label: String) -> [String] {
        text.split(whereSeparator: \.isNewline).compactMap { l in
            let t = l.trimmingCharacters(in: .whitespaces)
            guard t.hasPrefix(label + ":") else { return nil }
            let v = t.dropFirst(label.count + 1).trimmingCharacters(in: .whitespaces)
            return v.range(of: "^\\S+@[0-9a-fA-F]{7,40}$", options: .regularExpression) != nil ? v : nil
        }
    }
    return PinsDiffer(approved: pins("Approved"), would: pins("Would ship"), blocked: text.contains("Nothing was deployed"))
}

/// One GitHub compare page per repo found on both sides.
public func compareLinks(_ p: PinsDiffer) -> [(repo: String, url: URL)] {
    func split(_ pin: String) -> (String, String)? {
        let parts = pin.split(separator: "@", maxSplits: 1).map(String.init)
        return parts.count == 2 ? (parts[0], parts[1]) : nil
    }
    let would = Dictionary(p.would.compactMap(split), uniquingKeysWith: { a, _ in a })
    return p.approved.compactMap(split).compactMap { repo, from in
        guard let to = would[repo], from != to, let url = URL(string: "https://github.com/\(repo)/compare/\(from)...\(to)") else { return nil }
        return (repo, url)
    }
}

/// "Ship it anyway…": the dispatcher reads the reason on the first line and the pins under `Ship pins:`.
public func shipAnywayAnswer(reason: String, pins: [String]) -> String {
    let one = reason.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: " ")
    return "ship anyway: \(one)\nShip pins:\n" + pins.joined(separator: "\n")
}
/// "Test it again from local": the dispatcher sends prod to Backlog, and Cherry Flow starts the stages again.
public let testAgainAnswer = stageRejectAnswer("pins differ, test it again from local")

// MARK: Notifications and the build

/// "Cherry Flow for iPad: production is ready to test" for a stage, else as before.
public func deliverableAlert(_ d: Deliverable, settings: ProjectSettings? = nil) -> Alert {
    if let s = d.awaiting {
        let place: String = switch s.kind {
        case .local: coreText("the local stage", table: "AppMessages")
        case .dev: s.environment ?? s.kind.rawValue
        case .prod:
            if let env = s.environment, !env.isEmpty, !(s.usesDefaultEnvironment(settings: settings) && env == "production") { env }
            else { coreText("production", table: "Deliverables") }
        }
        return Alert(id: "deliverable-\(d.id)", kind: .deliverable, title: coreText("%@: %@ is ready to test", table: "AppMessages", d.name, place),
                     body: d.promise.isEmpty ? "\(d.project), \(d.feature)" : d.promise, card: d.id)
    }
    return Alert(id: "deliverable-\(d.id)", kind: .deliverable, title: coreText("%@ is ready to try", table: "AppMessages", d.name), body: d.promise.isEmpty ? "\(d.project), \(d.feature)" : d.promise, card: d.id)
}

/// The running app was built from `built`; `main` is now at `head`. `mainInBuild` is git's answer to "is `head` an ancestor
/// of `built`" (the build holds every commit of main), and `sameTree` to "do the two commits hold the same code".
/// Stale only when main has commits the build lacks and they change the code (CF-355): a build equal to main, ahead of it,
/// or from a branch main merged with nothing else since, is not stale. Anything unknown is not stale either.
public func buildIsStale(built: String?, head: String?, mainInBuild: Bool?, sameTree: Bool?) -> Bool {
    guard let b = built?.lowercased(), let h = head?.lowercased(), b.count >= 7, h.count >= 7 else { return false }
    if h.hasPrefix(b) || b.hasPrefix(h) { return false }
    return mainInBuild == false && sameTree == false
}

/// Reads main in the repo the app was built from (`origin/main` as last fetched, else the local `main`, which a clone
/// kept on another branch leaves behind) and asks git whether the build holds it. Local only, no network. A git failure
/// (no repo, the build commit missing) leaves the answer unknown.
public func readMainForBuild(built: String, repo: URL, runner: CommandRunner) -> (head: String?, mainInBuild: Bool?, sameTree: Bool?) {
    var head: String?
    for ref in ["origin/main", "main"] {
        let r = runner.run(["git", "rev-parse", "--verify", "--quiet", ref + "^{commit}"], in: repo)
        let sha = r.out.trimmingCharacters(in: .whitespacesAndNewlines)
        if r.status == 0, !sha.isEmpty { head = sha; break }
    }
    guard let head else { return (nil, nil, nil) }
    func answer(_ args: [String]) -> Bool? {
        switch runner.run(args, in: repo).status {
        case 0: return true
        case 1: return false
        default: return nil
        }
    }
    let inBuild = answer(["git", "merge-base", "--is-ancestor", head, built])
    guard inBuild == false else { return (head, inBuild, nil) }
    return (head, false, answer(["git", "diff", "--quiet", built, head]))
}

/// The stale banner shows unless it was closed while `main` was at this same head; a new head brings it back.
public func staleBannerShows(stale: Bool, head: String?, dismissedHead: String?) -> Bool {
    guard stale else { return false }
    guard let head, let dismissedHead else { return true }
    return head.lowercased() != dismissedHead.lowercased()
}
