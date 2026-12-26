import Foundation

// New feature drafts (step 4, part D): every interview in progress, kept per board, archived after 14 days untouched,
// never deleted without him. Spec: specs/step-4-new-feature.md R73.

/// Every New feature interview on one board, by id.
public struct FeatureDrafts: Codable, Equatable, Sendable {
    public private(set) var drafts: [String: FeatureDraft] = [:]
    public init() {}

    public func draft(_ id: String) -> FeatureDraft? { drafts[id] }
    /// Adds or replaces it.
    public mutating func save(_ d: FeatureDraft) { drafts[d.id] = d }
    public mutating func remove(_ id: String) { drafts[id] = nil }

    /// Not archived, the one touched last first.
    public var active: [FeatureDraft] {
        drafts.values.filter { $0.archivedAt == nil }.sorted { ($0.touchedAt, $0.id) > ($1.touchedAt, $1.id) }
    }
    /// Archived, the one archived last first.
    public var archived: [FeatureDraft] {
        drafts.values.compactMap { d in d.archivedAt.map { (d, $0) } }.sorted { ($0.1, $0.0.id) > ($1.1, $1.0.id) }.map(\.0)
    }

    /// How long a draft can sit untouched before it is archived.
    public static let staleAfter: TimeInterval = 14 * 24 * 3600

    /// Archives drafts untouched for 14 days and returns their ids, sorted. Nothing is deleted.
    public mutating func archiveStale(now: Date) -> [String] {
        let stale = drafts.values.filter { $0.archivedAt == nil && now.timeIntervalSince($0.touchedAt) >= Self.staleAfter }.map(\.id).sorted()
        for id in stale { drafts[id]?.archivedAt = now }
        return stale
    }

    /// Brings an archived draft back and touches it, so it is not archived again at once. False if there is no such draft.
    @discardableResult public mutating func restore(id: String, now: Date = Date()) -> Bool {
        guard drafts[id] != nil else { return false }
        drafts[id]?.archivedAt = nil
        drafts[id]?.touchedAt = now
        return true
    }
}

// MARK: The file

/// `feature-drafts-<board>.json` in `folder`, the board name cut to ASCII letters and digits like the deliverables file.
public func featureDraftsFile(folder: URL, board: String) -> URL {
    folder.appendingPathComponent("feature-drafts-\(board.filter { $0.isASCII && ($0.isLetter || $0.isNumber) }).json")
}

/// Reads the drafts. A missing file is no drafts. A file that can't be understood holds what he wrote, so it is renamed
/// `.unreadable-<seconds>.json` and never overwritten; `keptAside` says where it went. Throws only when the file can't be opened or moved.
public func loadFeatureDrafts(from file: URL, now: Date) throws -> (drafts: FeatureDrafts, keptAside: URL?) {
    let files = FileManager.default
    guard files.fileExists(atPath: file.path) else { return (FeatureDrafts(), nil) }
    let data = try Data(contentsOf: file)
    if let saved = try? JSONDecoder().decode(FeatureDrafts.self, from: data) { return (saved, nil) }
    let base = file.deletingPathExtension().lastPathComponent + ".unreadable-\(Int(now.timeIntervalSince1970))"
    var aside = file.deletingLastPathComponent().appendingPathComponent(base + ".json"), n = 1
    while files.fileExists(atPath: aside.path) { n += 1; aside = file.deletingLastPathComponent().appendingPathComponent("\(base)-\(n).json") }
    try files.moveItem(at: file, to: aside)
    return (FeatureDrafts(), aside)
}

/// Writes the drafts in one go, making the folder if needed.
public func saveFeatureDrafts(_ drafts: FeatureDrafts, to file: URL) throws {
    try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try JSONEncoder().encode(drafts).write(to: file, options: .atomic)
}

// MARK: Transitions

extension FeatureDraft {
    /// Takes in a helper reply written against `revision`. A reply to an older revision, or a lock proposal once he locked,
    /// changes nothing and returns false.
    @discardableResult public mutating func apply(_ reply: FeatureReply, revision: Int, now: Date) -> Bool {
        guard revision == self.revision else { return false }
        if locked, case .proposeLock = reply { return false }
        switch reply {
        case let .started(feature, size):
            deliverable.feature = feature.trimmingCharacters(in: .whitespacesAndNewlines); self.size = size
        case let .question(q):
            // CF-479: past his limit only a lock proposal is taken; a question already asked may still be rewritten.
            if atQuestionLimit && !asked.contains(where: { $0.id == q.id }) { return false }
            open = q
            oneMoreThing = nil
            if let i = asked.firstIndex(where: { $0.id == q.id }) { asked[i] = q } else { asked.append(q) }
        case let .proposeLock(proposed):
            take(proposed, afterMore: oneMoreThing != nil)
            open = nil
            oneMoreThing = nil
        case let .research(notes):
            var p = plan ?? FeaturePlan(); p.research = notes; plan = p
            phase = .cards
        case let .plan(p):
            var next = p
            if next.research.isEmpty { next.research = plan?.research ?? [] }
            // A revision without a flow, or with an invalid one, keeps the earlier flow; a new valid flow replaces it.
            if next.userFlow == nil { next.userFlow = plan?.userFlow }
            // Not so the infra diagram: the planner leaves it out when the plan no longer touches infrastructure, so none means none.
            plan = next
            phase = .check
        case let .verdict(v):
            // The last failed verdict stays on the plan as objections; a pass clears them.
            plan?.objections = v.passed ? [] : v.findings
            if v.passed { phase = .review }
        }
        bump(now)
        return true
    }

    /// Logs his answer and fills the panel line its question names. Refused (false, no change) when no question he was asked has
    /// that id, when the answer holds nothing, when the question was answered already and its line was not reopened, or once locked.
    @discardableResult public mutating func answer(_ a: FeatureAnswer, now: Date) -> Bool {
        guard !locked, let q = asked.first(where: { $0.id == a.question }) ?? open.flatMap({ $0.id == a.question ? $0 : nil }) else { return false }
        let chosen = a.chosen.map(trimmed).filter { !$0.isEmpty }
        let typed = (a.typed ?? "").components(separatedBy: .newlines).map(trimmed).filter { !$0.isEmpty }
        let items = chosen + typed
        guard !items.isEmpty else { return false }
        if answers.contains(where: { $0.question == a.question }) { guard let field = q.field, reopened.contains(field) else { return false } }
        if let field = q.field {
            if field == .runsIn, let current = deliverable.stages {
                deliverable.stages = stageChoices(from: (chosen.isEmpty ? typed : chosen).joined(separator: ", "), current: current,
                                                  typedReason: chosen.isEmpty || typed.isEmpty ? nil : typed.joined(separator: " "))
            } else if field == .runsIn { deliverable.runsIn = place(chosen: chosen, typed: typed, question: q) } else { fill(field, items) }
            deliverable.defaulted.remove(field)
            reopened.remove(field)
        }
        answers.append(a)
        if open?.id == a.question { open = nil }
        oneMoreThing = nil
        bump(now)
        return true
    }

    /// Clears a filled line so the interviewer asks it again; the closed question and the bumped revision stop any reply on the way.
    /// The line is kept in `reopened` until it is answered again. Returns the field, or nil when the line was empty and not defaulted,
    /// or once locked.
    @discardableResult public mutating func reopen(field: DeliverableField, now: Date) -> DeliverableField? {
        guard !locked, filled(field) || deliverable.defaulted.contains(field) else { return nil }
        fill(field, [])
        deliverable.defaulted.remove(field)
        reopened.insert(field)
        open = nil
        oneMoreThing = nil
        bump(now)
        return field
    }

    /// He locks the deliverable; research comes next.
    public mutating func lock(now: Date) {
        locked = true; open = nil; phase = .research
        bump(now)
    }

    /// "That's enough": every empty line becomes a marked default. Where it runs defaults to production. Refused once locked.
    @discardableResult public mutating func enough(now: Date) -> Bool {
        guard !locked else { return false }
        // CF-479: at his question limit, what is still open is recorded as needing clarification, not only marked a default.
        // A reopened line counts as open even when it still shows a value, such as the stages.
        let pending = open.flatMap { q in answers.contains { $0.question == q.id } ? nil : q }
        let openFields = DeliverableField.allCases.filter { (!filled($0) || reopened.contains($0)) && $0 != pending?.field }
        for field in DeliverableField.allCases where !filled(field) { deliverable.defaulted.insert(field) }
        if deliverable.runsIn == nil { deliverable.runsIn = .production }
        if atQuestionLimit {
            // After the defaults above, so each point names what the lock keeps for its line.
            var points = deliverable.needsClarification ?? []
            if let q = pending { points.append("[NEEDS CLARIFICATION: \(q.text) — default: \(q.recommended.label) — owner: Sergio]") }
            for field in openFields where !points.contains(limitPoint(field)) { points.append(limitPoint(field)) }
            if !points.isEmpty { deliverable.needsClarification = points }
        }
        saidEnough = true
        reopened = []
        open = nil
        bump(now)
        return true
    }

    /// Renames the feature, spaces collapsed. Refused (false) when empty or when a deliverable or topic of the project already has
    /// the name, ignoring case, accents and extra spaces.
    @discardableResult public mutating func rename(feature: String, existing: [String], now: Date = Date()) -> Bool {
        let name = collapsed(feature)
        guard !name.isEmpty, !existing.contains(where: { folded($0) == folded(name) }) else { return false }
        deliverable.feature = name
        bump(now)
        return true
    }

    /// "One more thing" on the lock card: reopens no line, but a lock proposal that answers it may change lines he answered.
    /// The bumped revision stops any reply on the way. Refused when empty or once locked.
    @discardableResult public mutating func more(_ text: String, now: Date) -> Bool {
        let text = trimmed(text)
        guard !locked, !text.isEmpty else { return false }
        oneMoreThing = text
        open = nil
        bump(now)
        return true
    }

    /// The cards were made: their ids are kept until the deliverable is saved.
    public mutating func markCreated(_ ids: [String: String], now: Date) {
        created = ids
        phase = .created
        bump(now)
    }

    /// CF-479: the open point for a line left open, or reopened, at his question limit.
    /// Its default is what the lock keeps on that line, or "none".
    private func limitPoint(_ field: DeliverableField) -> String {
        "[NEEDS CLARIFICATION: the \(field.rawValue) line was not settled before the question limit — default: \(keptValue(field)) — owner: Sergio]"
    }

    /// What the line holds now, in one line. Where it runs: from the stages when the draft has them, else Production or the test name.
    private func keptValue(_ field: DeliverableField) -> String {
        let d = deliverable
        let value: String
        switch field {
        case .name: value = d.name
        case .promise: value = d.promise
        case .steps: value = d.steps
        case .link: value = d.link
        case .outOfScope: value = d.outOfScope.joined(separator: "; ")
        case .scenarios: value = d.scenarios.map { "\($0.id): \($0.text)" }.joined(separator: "; ")
        case .runsIn:
            // With stages, they alone say where it runs: the furthest stage on, and none when every stage is off.
            if let stages = d.stages {
                func on(_ kind: StageKind) -> StageChoice? { stages.first { $0.kind == kind && $0.on } }
                if on(.prod) != nil { value = "Production" }
                else if let dev = on(.dev) { value = dev.environment ?? "dev" }
                else if on(.local) != nil { value = "local" }
                else { value = "" }
            } else {
                switch d.runsIn {
                case .production: value = "Production"
                case .test(let name): value = name
                case nil: value = ""
                }
            }
        }
        let flat = value.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: " ")
        return flat.isEmpty ? "none" : flat
    }

    private mutating func bump(_ now: Date) { revision += 1; touchedAt = now }

    /// Takes the lines a lock proposal fills. A line is marked a default when the proposal lists it in `defaulted`, or when he said
    /// "That's enough". Never touches a line he reopened, and keeps the feature name once set. A line he answered or edited is kept,
    /// except right after "one more thing" (`afterMore`), when the proposal may change it.
    private mutating func take(_ proposed: DeliverableDraft, afterMore: Bool) {
        if deliverable.feature.isEmpty { deliverable.feature = collapsed(proposed.feature) }
        // CF-479: the open points are the proposal's own list, kept whole even when a line they name was reopened.
        deliverable.needsClarification = proposed.needsClarification
        // At his limit a reopened line can't be asked again, so it is listed as open whatever the proposal says.
        if atQuestionLimit {
            var points = deliverable.needsClarification ?? []
            for field in DeliverableField.allCases where reopened.contains(field) && !points.contains(limitPoint(field)) { points.append(limitPoint(field)) }
            deliverable.needsClarification = points.isEmpty ? nil : points
        }
        var theirs = self; theirs.deliverable = proposed
        let answered = Set(answers.compactMap { a in asked.first { $0.id == a.question }?.field })
        for field in DeliverableField.allCases where theirs.filled(field) {
            // His answers are the short options he picked; the proposal is the interviewer's full wording built from them, and
            // it is what Lock saves. So the proposal fills every line (the panel then shows exactly what will be locked), except a
            // line he reopened, whose new answer is still on its way.
            let his = answered.contains(field) || (filled(field) && !deliverable.defaulted.contains(field))
            guard !reopened.contains(field) else { continue }
            let before = deliverable
            switch field {
            case .name: deliverable.name = proposed.name
            case .promise: deliverable.promise = proposed.promise
            case .scenarios: deliverable.scenarios = proposed.scenarios
            case .runsIn: if deliverable.stages == nil { deliverable.runsIn = proposed.runsIn } // stages change only by his answers
            case .outOfScope: deliverable.outOfScope = proposed.outOfScope
            case .steps: deliverable.steps = proposed.steps
            case .link: deliverable.link = proposed.link
            }
            if his && deliverable == before { continue } // unchanged, still his
            // A line he answered is his decision in the interviewer's words: never marked as a default to check.
            if answered.contains(field) { deliverable.defaulted.remove(field) }
            else if proposed.defaulted.contains(field) || saidEnough { deliverable.defaulted.insert(field) } else { deliverable.defaulted.remove(field) }
        }
    }

    /// Production when the answer, read loosely, says production ("In production", "Produção", "live"), or picks an option described
    /// that way. Otherwise the test place, without a leading "test:". Typed text wins over a pick.
    private func place(chosen: [String], typed: [String], question q: FeatureQuestion) -> RunsIn? {
        let words: Set<String> = ["production", "prod", "in production", "live", "producao", "produccion"]
        func isProduction(_ s: String) -> Bool { words.contains(normalised(s)) }
        func test(_ s: String) -> RunsIn {
            let lower = s.lowercased()
            let rest = lower.hasPrefix("test:") || lower.hasPrefix("test ") ? trimmed(String(s.dropFirst(5))) : s
            return .test(rest.isEmpty ? s : rest)
        }
        if !typed.isEmpty { let text = typed.joined(separator: " "); return isProduction(text) ? .production : test(text) }
        guard let label = chosen.first else { return nil }
        let option = ([q.recommended] + q.alternatives).first { $0.label == label }
        return isProduction(label) || option.map({ isProduction($0.detail) }) == true ? .production : test(label)
    }

    private func filled(_ field: DeliverableField) -> Bool {
        let d = deliverable
        switch field {
        case .name: return !d.name.isEmpty
        case .promise: return !d.promise.isEmpty
        case .scenarios: return !d.scenarios.isEmpty
        case .runsIn: return d.runsIn != nil || d.stages != nil
        case .outOfScope: return !d.outOfScope.isEmpty
        case .steps: return !d.steps.isEmpty
        case .link: return !d.link.isEmpty
        }
    }

    /// Puts the answer's items in the line. No items clears it. Where it runs is only cleared here.
    private mutating func fill(_ field: DeliverableField, _ items: [String]) {
        let text = items.joined(separator: "\n")
        switch field {
        case .name: deliverable.name = text
        case .promise: deliverable.promise = text
        case .steps: deliverable.steps = text
        case .link: deliverable.link = text
        case .outOfScope: deliverable.outOfScope = items
        case .scenarios: deliverable.scenarios = items.enumerated().map { AcceptanceScenario(id: "S\($0.offset + 1)", text: $0.element) }
        case .runsIn: deliverable.runsIn = nil // an answer sets it through place(chosen:typed:question:)
        }
    }
}

/// Share of all answers that took the recommendation, or nil with no answers (decision 27).
public func recommendationRate(_ drafts: [FeatureDraft]) -> Double? {
    let answers = drafts.flatMap(\.answers)
    guard !answers.isEmpty else { return nil }
    return Double(answers.filter(\.tookRecommendation).count) / Double(answers.count)
}

private func trimmed(_ s: String) -> String { s.trimmingCharacters(in: .whitespacesAndNewlines) }
/// Lowercased, accents and text in parentheses dropped, punctuation made spaces, spaces collapsed.
private func normalised(_ s: String) -> String {
    let t = s.lowercased().replacingOccurrences(of: "\\([^)]*\\)", with: " ", options: .regularExpression)
        .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    let marks = CharacterSet.punctuationCharacters.union(.symbols)
    return collapsed(String(String.UnicodeScalarView(t.unicodeScalars.map { marks.contains($0) ? " " : $0 })))
}
/// Inner runs of spaces made one, ends trimmed.
private func collapsed(_ s: String) -> String { s.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
/// For comparing names: spaces collapsed, case and accents ignored.
private func folded(_ s: String) -> String { collapsed(s).folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil) }

extension FeatureDraft {
    /// The deliverable saved once its cards are created, with the language the feature started in. With stages, the rollout is
    /// the last stage card that is on; without, it is `rollout`. Either way it keeps the plan's user flow and infra diagram.
    public func createdDeliverable(rollout: String?, stageCards: [StageKind: String], settings: ProjectSettings?, at: Date) -> Deliverable {
        var made = deliverable.stages == nil
            ? Deliverable(draft: deliverable, project: project, rollout: rollout, estimate: estimate, at: at, language: language)
            : Deliverable(draft: deliverable, project: project, rollout: nil, estimate: estimate, at: at, stageCards: stageCards, settings: settings, language: language)
        made.userFlow = plan?.userFlow
        made.infraDiagram = plan?.infraDiagram
        return made
    }
}
