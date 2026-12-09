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
    /// Takes in a helper reply written against `revision`. A reply to an older revision changes nothing and returns false.
    @discardableResult public mutating func apply(_ reply: FeatureReply, revision: Int, now: Date) -> Bool {
        guard revision == self.revision else { return false }
        switch reply {
        case let .started(feature, size):
            deliverable.feature = feature.trimmingCharacters(in: .whitespacesAndNewlines); self.size = size
        case let .question(q):
            open = q
            if let i = asked.firstIndex(where: { $0.id == q.id }) { asked[i] = q } else { asked.append(q) }
        case let .proposeLock(proposed):
            let feature = deliverable.feature
            deliverable = proposed
            if proposed.feature.trimmingCharacters(in: .whitespaces).isEmpty { deliverable.feature = feature }
            open = nil
        case let .research(notes):
            var p = plan ?? FeaturePlan(); p.research = notes; plan = p
            phase = .cards
        case let .plan(p):
            var next = p
            if next.research.isEmpty { next.research = plan?.research ?? [] }
            plan = next
            phase = .check
        case let .verdict(v):
            if v.passed { phase = .review }
        }
        bump(now)
        return true
    }

    /// Logs his answer and fills the panel line its question names. False if no question he was asked has that id.
    @discardableResult public mutating func answer(_ a: FeatureAnswer, now: Date) -> Bool {
        guard let q = asked.first(where: { $0.id == a.question }) ?? open.flatMap({ $0.id == a.question ? $0 : nil }) else { return false }
        let items = (a.chosen + (a.typed ?? "").components(separatedBy: .newlines)).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        if let field = q.field {
            fill(field, items)
            deliverable.defaulted.remove(field)
        }
        answers.append(a)
        if open?.id == a.question { open = nil }
        bump(now)
        return true
    }

    /// Clears a filled line so the interviewer asks it again; the closed question and the bumped revision stop any reply on the way.
    /// Returns the field, or nil when the line was empty.
    @discardableResult public mutating func reopen(field: DeliverableField, now: Date) -> DeliverableField? {
        guard filled(field) else { return nil }
        fill(field, [])
        deliverable.defaulted.remove(field)
        open = nil
        bump(now)
        return field
    }

    /// Lines he answered and then reopened, still empty: what the interviewer must ask again.
    /// Kept in the draft itself, so it survives a restart without a field of its own.
    public var reopened: Set<DeliverableField> {
        let answered = Set(answers.compactMap { a in asked.first { $0.id == a.question }?.field })
        return answered.filter { !filled($0) && !deliverable.defaulted.contains($0) }
    }

    /// He locks the deliverable; research comes next.
    public mutating func lock(now: Date) {
        locked = true; open = nil; phase = .research
        bump(now)
    }

    /// "That's enough": every empty line becomes a marked default. Where it runs defaults to production.
    public mutating func enough(now: Date) {
        for field in DeliverableField.allCases where !filled(field) { deliverable.defaulted.insert(field) }
        if deliverable.runsIn == nil { deliverable.runsIn = .production }
        open = nil
        bump(now)
    }

    /// Renames the feature. Refused (false) when empty or when a deliverable or topic of the project already has the name, ignoring case.
    @discardableResult public mutating func rename(feature: String, existing: [String], now: Date = Date()) -> Bool {
        let name = feature.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !existing.contains(where: { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == name.lowercased() }) else { return false }
        deliverable.feature = name
        bump(now)
        return true
    }

    private mutating func bump(_ now: Date) { revision += 1; touchedAt = now }

    private func filled(_ field: DeliverableField) -> Bool {
        let d = deliverable
        switch field {
        case .name: return !d.name.isEmpty
        case .promise: return !d.promise.isEmpty
        case .scenarios: return !d.scenarios.isEmpty
        case .runsIn: return d.runsIn != nil
        case .outOfScope: return !d.outOfScope.isEmpty
        case .steps: return !d.steps.isEmpty
        case .link: return !d.link.isEmpty
        }
    }

    /// Puts the answer's items in the line. No items clears it.
    private mutating func fill(_ field: DeliverableField, _ items: [String]) {
        let text = items.joined(separator: "\n")
        switch field {
        case .name: deliverable.name = text
        case .promise: deliverable.promise = text
        case .steps: deliverable.steps = text
        case .link: deliverable.link = text
        case .outOfScope: deliverable.outOfScope = items
        case .scenarios: deliverable.scenarios = items.enumerated().map { AcceptanceScenario(id: "S\($0.offset + 1)", text: $0.element) }
        case .runsIn:
            if let place = items.first { deliverable.runsIn = place.lowercased().hasPrefix("prod") ? .production : .test(place) } else { deliverable.runsIn = nil }
        }
    }
}

/// Share of all answers that took the recommendation, or nil with no answers (decision 27).
public func recommendationRate(_ drafts: [FeatureDraft]) -> Double? {
    let answers = drafts.flatMap(\.answers)
    guard !answers.isEmpty else { return nil }
    return Double(answers.filter(\.tookRecommendation).count) / Double(answers.count)
}
