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
    // On Cherry Flow a card is also named by its CF id, which is the dispatcher's key.
    let finished = Set(all.filter { $0.0 == .done }.flatMap { $0.1.flatMap { [$0.shortLink, $0.id] } })
        .union(dispatcher.cards.filter { $0.value.phase == .done }.flatMap { [$0.value.shortLink, $0.key] })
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
            let cloneFailure = list.flatMap { dispatcher.activeCloneFailure(for: c, in: $0) }
            let started = phase != nil || list.map { [.building, .verifying, .needsYou, .done].contains($0) } ?? false
            return FeatureCard(id: c.id, project: project, feature: feature(of: c, title: title, features), seen: SeenCard(title: title, shortLink: c.shortLink, stage: cloneFailure == nil ? stage : .needsYou, started: started))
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

    /// The status as the Deliverables screen shows it, in the app's language. `rawValue` stays English for the vault.
    public var shown: String {
        switch self {
        case .planned: coreText("Planned", table: "Deliverables")
        case .inProgress: coreText("In progress", table: "Deliverables")
        case .waitingForYou: coreText("Waiting for you", table: "Deliverables")
        case .rollingOut: coreText("Rolling out", table: "Deliverables")
        case .ready: coreText("Ready to try", table: "Deliverables")
        case .accepted: coreText("Accepted", table: "Deliverables")
        }
    }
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
    /// What New feature settled (step 4). Empty for deliverables described by hand.
    public var scenarios: [AcceptanceScenario] = []
    /// Nil means production, as before step 4.
    public var runsIn: RunsIn?
    public var outOfScope: [String] = []
    public var estimate: FeatureEstimate?
    public var plannedAt: Date?
    /// Step 8: the chosen stages in order, local, dev, prod. Empty for deliverables with a single rollout card.
    public var stages: [Stage] = []
    /// Stages of earlier rounds, voided when a fix restarted them.
    public var history: [Stage] = []
    /// The language its helpers write in, copied from the feature's draft at lock. Nil for older data and hand-made deliverables: English.
    public var language: OutputLanguage?
    /// The language to pass to its prompts.
    public var outputLanguage: OutputLanguage { language ?? .en }
    /// One PR per repo for the whole feature, copied from the draft at lock. Nil for older deliverables: one PR per task.
    public var singlePR: Bool?
    public var isSinglePR: Bool { singlePR == true }
    /// The single PR of each repo, `owner/name` to its URL. Empty until one is opened.
    public var singlePRs: [String: URL] = [:]
    /// The user's path through the feature. Nil for deliverables saved before it existed or planned without one.
    public var userFlow: UserFlow?
    /// What it adds, changes or removes in the infrastructure. Nil for deliverables saved before it existed or planned without one.
    public var infraDiagram: InfraDiagram?
    /// Step 12: his results for the stage (or rollout) he is testing now.
    public var testRun: TestRun?
    /// Step 12: Haiku's wording for the plan, used while its key matches.
    public var wording: TestWording?
    /// Step 12c: what the dispatcher says of each stage card, refreshed on every look and not saved: `resume.to` while the card
    /// asks him ("stage" is his approval), and the cards it stopped.
    public var stageAsks: [String: String] = [:]
    public var stoppedStages: Set<String> = []
    fileprivate var announced = false
    /// The cards there were when it was last ready or accepted.
    fileprivate var settled: Set<String>?

    public init(id: String = UUID().uuidString, project: String, feature: String, name: String, promise: String = "", steps: String = "", link: String = "", rollout: String? = nil) {
        self.id = id; self.project = project; self.feature = feature; self.name = name; self.promise = promise; self.steps = steps; self.link = link; self.rollout = rollout
    }

    /// From a locked draft. Lines filled with a default after "That's enough" stay marked suggested.
    public init(draft: DeliverableDraft, project: String, rollout: String?, estimate: FeatureEstimate?, at: Date, language: OutputLanguage? = nil) {
        self.init(project: project, feature: draft.feature, name: draft.name, promise: draft.promise, steps: draft.steps, link: draft.link, rollout: rollout)
        self.language = language; singlePR = draft.singlePR
        scenarios = draft.scenarios; runsIn = draft.runsIn; outOfScope = draft.outOfScope; self.estimate = estimate; plannedAt = at
        suggested = Set(draft.defaulted.compactMap { f in [DeliverableField.steps: "steps", .link: "link"][f] })
    }

    /// Step 8: from a locked draft with stages, and the stage cards created for it.
    public init(draft: DeliverableDraft, project: String, rollout: String?, estimate: FeatureEstimate?, at: Date,
                stageCards: [StageKind: String], settings: ProjectSettings?, language: OutputLanguage? = nil) {
        self.init(draft: draft, project: project, rollout: rollout ?? (draft.stages?.last(where: \.on)).flatMap { stageCards[$0.kind] }, estimate: estimate, at: at,
                  language: language)
        let defaults = defaultStageChoices(settings)
        stages = (draft.stages ?? []).map { c in
            let fallback = defaults.first { $0.kind == c.kind }
            let env = c.kind == .local ? nil : c.environment ?? fallback?.environment
            let isDefault: Bool?
            if c.kind == .local {
                isDefault = nil
            } else if let chosen = c.environment {
                if let explicit = c.defaultEnvironment {
                    isDefault = explicit
                } else {
                    let named = c.kind == .dev ? settings?.devName : c.kind == .prod ? settings?.prodName : nil
                    isDefault = named == nil && chosen == (c.kind == .dev ? "dev" : c.kind == .prod ? "production" : nil)
                }
            } else {
                isDefault = fallback?.defaultEnvironment == true
            }
            return c.on
                ? Stage(kind: c.kind, environment: env, defaultEnvironment: isDefault, card: stageCards[c.kind])
                : Stage(kind: c.kind, environment: env, defaultEnvironment: isDefault, decided: .skipped, reason: c.reason)
        }
    }

    private enum CodingKeys: String, CodingKey {
        case id, project, feature, name, promise, steps, link, rollout, suggested, cards, complaint, acceptedAt, job, finishTried, announced, settled
        case scenarios, runsIn, outOfScope, estimate, plannedAt
        case stages, history
        case language
        case singlePR, singlePRs
        case testRun, wording
        case userFlow
        case infraDiagram
    }
    /// Files written before step 4 have none of its fields.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id); project = try c.decode(String.self, forKey: .project); feature = try c.decode(String.self, forKey: .feature)
        name = try c.decode(String.self, forKey: .name); promise = try c.decode(String.self, forKey: .promise)
        steps = try c.decode(String.self, forKey: .steps); link = try c.decode(String.self, forKey: .link)
        rollout = try c.decodeIfPresent(String.self, forKey: .rollout); suggested = try c.decode(Set<String>.self, forKey: .suggested)
        cards = try c.decode([String: SeenCard].self, forKey: .cards); complaint = try c.decodeIfPresent(Complaint.self, forKey: .complaint)
        acceptedAt = try c.decodeIfPresent(Date.self, forKey: .acceptedAt); job = try c.decodeIfPresent(Job.self, forKey: .job)
        finishTried = try c.decode(Bool.self, forKey: .finishTried); announced = try c.decode(Bool.self, forKey: .announced)
        settled = try c.decodeIfPresent(Set<String>.self, forKey: .settled)
        scenarios = try c.decodeIfPresent([AcceptanceScenario].self, forKey: .scenarios) ?? []
        runsIn = try c.decodeIfPresent(RunsIn.self, forKey: .runsIn)
        outOfScope = try c.decodeIfPresent([String].self, forKey: .outOfScope) ?? []
        estimate = try c.decodeIfPresent(FeatureEstimate.self, forKey: .estimate)
        plannedAt = try c.decodeIfPresent(Date.self, forKey: .plannedAt)
        stages = try c.decodeIfPresent([Stage].self, forKey: .stages) ?? []
        history = try c.decodeIfPresent([Stage].self, forKey: .history) ?? []
        language = try c.decodeIfPresent(OutputLanguage.self, forKey: .language)
        singlePR = try c.decodeIfPresent(Bool.self, forKey: .singlePR)
        singlePRs = try c.decodeIfPresent([String: URL].self, forKey: .singlePRs) ?? [:]
        testRun = try c.decodeIfPresent(TestRun.self, forKey: .testRun)
        wording = try c.decodeIfPresent(TestWording.self, forKey: .wording)
        userFlow = try c.decodeIfPresent(UserFlow.self, forKey: .userFlow)
        infraDiagram = try c.decodeIfPresent(InfraDiagram.self, forKey: .infraDiagram)
    }

    /// From the first start of one of its cards until the last is done, or now. Split as `cycleTime` splits it:
    /// a moment is the agents' while one of them works, and his while a card waits for him and no agent works.
    public func elapsed(now: Date, events: [PhaseEvent]) -> Elapsed? {
        let links = Set(counted.values.map(\.shortLink))
        let byCard = Dictionary(grouping: events.enumerated().filter { links.contains($0.element.card) && $0.element.at <= now }, by: \.element.card)
            .mapValues { $0.sorted { ($0.element.at, $0.offset) < ($1.element.at, $1.offset) }.map(\.element) }
        let begins = byCard.values.compactMap { $0.first { $0.to == .starting || $0.to == .building } }.map(\.at)
        guard let first = begins.min() else { return nil }
        let finished = links.allSatisfy { byCard[$0]?.last?.to == .done }
        let end = finished ? byCard.values.compactMap(\.last?.at).max() ?? now : now
        // Each card's phases as spans, from its first start on.
        var spans: [(from: Date, to: Date, phase: Phase)] = []
        for steps in byCard.values {
            guard let s = steps.firstIndex(where: { $0.to == .starting || $0.to == .building }) else { continue }
            for i in s..<steps.count { spans.append((steps[i].at, i + 1 < steps.count ? steps[i + 1].at : end, steps[i].to)) }
        }
        let cuts = Set(spans.flatMap { [$0.from, $0.to] } + [first, end]).filter { $0 >= first && $0 <= end }.sorted()
        var agents = 0.0, you = 0.0
        for (a, b) in zip(cuts, cuts.dropFirst()) {
            let here = spans.filter { $0.from <= a && $0.to >= b }.map(\.phase)
            if here.contains(where: [.starting, .building, .ci, .verifying, .deciding, .waiting].contains) { agents += b.timeIntervalSince(a) }
            else if here.contains(where: [.asking, .approval].contains) { you += b.timeIntervalSince(a) }
        }
        let total = end.timeIntervalSince(first), share = agents + you > 0 ? agents / (agents + you) : 1
        return Elapsed(total: total, agents: total * share, you: total - total * share)
    }

    /// "estimated 6–9 h, now 7 h", or only the estimate before anything started.
    /// Shown on the Deliverables screen: in the app's language, hours written the way `locale` writes them.
    public func estimateLine(now: Date, events: [PhaseEvent], locale: Locale = .current) -> String? {
        guard let estimate else { return nil }
        let low = hours(estimate.total.p50, locale), high = hours(estimate.total.p85, locale)
        guard let took = elapsed(now: now, events: events) else { return coreText("estimated %@–%@ h", table: "Deliverables", low, high) }
        return coreText("estimated %@–%@ h, now %@ h", table: "Deliverables", low, high, hours(took.total, locale))
    }

    /// For an accepted deliverable with an estimate: the rollout card's repo, the estimated p50 and the time it took.
    public func calibrationSample(dispatcher: DispatcherData) -> CalibrationSample? {
        guard let acceptedAt, let estimate, let repo = rollout.flatMap({ dispatcher.cards[$0]?.repo }),
              let took = elapsed(now: acceptedAt, events: dispatcher.events) else { return nil }
        return CalibrationSample(repo: repo, estimated: estimate.total.p50, actual: took.total)
    }

    private var counted: [String: SeenCard] { cards.filter { $0.value.stage != .dropped } }
    private var rolledOut: Bool { rollout.flatMap { counted[$0] }?.stage == .done }
    private var awaitsFix: Bool { complaint.map { c in !counted.keys.contains { !c.cards.contains($0) } } ?? false }

    /// Worked out from the cards. Only his own answers are stored.
    public var status: DeliverableStatus {
        if acceptedAt != nil { return .accepted }
        if awaitsFix { return .inProgress }
        if !stages.isEmpty { return stagedStatus }
        let all = counted, open = all.filter { $0.value.stage != .done }
        if !all.isEmpty, open.isEmpty { return rolledOut ? .ready : .inProgress }
        if open.values.contains(where: { $0.stage == .needsYou }), !open.values.contains(where: { $0.stage == .moving }) { return .waitingForYou }
        if !all.values.contains(where: \.started) { return .planned }
        if open.count == 1, let rollout, open[rollout] != nil { return .rollingOut }
        return .inProgress
    }

    // MARK: Stages (step 8)

    /// The feature's cards, oldest id first, for its vault note.
    public var cardOrder: [String] { cards.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending } }

    /// The stage waiting for his approval: the first undecided one, its card asking him, every stage before it approved or skipped.
    public var awaiting: Stage? {
        for s in stages {
            if passed(s) { continue }
            guard s.decided == nil, let card = s.card, counted[card]?.stage == .needsYou, (stageAsks[card] ?? "stage") == "stage" else { return nil }
            return s
        }
        return nil
    }

    /// Step 12c: approved in the app, skipped, or its card done without his answer in the app (he approved on the card).
    public func passed(_ s: Stage) -> Bool {
        if s.decided == .approved || s.decided == .skipped { return true }
        return s.decided == nil && s.card.flatMap { counted[$0] }?.stage == .done
    }
    /// Step 12c: approved on its card, not in the app.
    public func approvedOnCard(_ s: Stage) -> Bool { s.decided == nil && passed(s) }

    /// Why the next stage is not moving: its card asks him something other than his approval, or the dispatcher stopped it.
    public enum StageTrouble: Equatable, Sendable { case question, stopped, pinsDiffer }
    /// Step 12c: the first stage not passed, when it is stuck.
    public var stuck: (stage: Stage, trouble: StageTrouble)? {
        guard let s = stages.first(where: { !passed($0) }), s.decided == nil, let card = s.card, let seen = counted[card] else { return nil }
        if seen.stage == .needsYou, stageAsks[card] == "pins" { return (s, .pinsDiffer) }
        if seen.stage == .needsYou, let to = stageAsks[card], to != "stage" { return (s, .question) }
        if stoppedStages.contains(card), seen.stage != .done { return (s, .stopped) }
        return nil
    }

    /// "Ready to try locally", "Ready on staging", "Ready in production", while a stage waits for him.
    public var stageLine: String? {
        guard let s = awaiting else { return nil }
        switch s.kind {
        case .local: return "Ready to try locally"
        case .dev: return "Ready on \(s.environment ?? "dev")"
        case .prod: return "Ready in \(s.environment ?? "production")"
        }
    }

    /// `stageLine` as the Deliverables screen shows it, in the app's language. `stageLine` stays English for the vault and nudges.
    public var shownStageLine: String? {
        guard let s = awaiting else { return nil }
        switch s.kind {
        case .local: return coreText("Ready to try locally", table: "Deliverables")
        case .dev: return s.environment.map { coreText("Ready on %@", table: "Deliverables", $0) } ?? coreText("Ready on dev", table: "Deliverables")
        case .prod: return s.environment.map { coreText("Ready in %@", table: "Deliverables", $0) } ?? coreText("Ready in production", table: "Deliverables")
        }
    }

    /// A stage of this round was rejected and its fix has not restarted the stages yet.
    public var hasActiveFix: Bool { stages.contains { $0.decided == .rejected } }

    /// He rejected a stage and the fix cards that joined since are all done: the stages start again (R173).
    public var needsRestart: Bool {
        guard let c = complaint, stages.contains(where: { $0.decided == .rejected }) else { return false }
        let fixes = counted.filter { !c.cards.contains($0.key) }
        return !fixes.isEmpty && fixes.values.allSatisfy { $0.stage == .done }
    }

    /// Stage cards of this round that are not done, to discard when the stages start again.
    public var staleStageCards: [String] {
        stages.compactMap(\.card).filter { counted[$0].map { $0.stage != .done } ?? false }.sorted()
    }

    private var stagedStatus: DeliverableStatus {
        if needsRestart { return .inProgress }
        if awaiting != nil { return .ready }
        let open = counted.filter { $0.value.stage != .done }
        if open.values.contains(where: { $0.stage == .needsYou }), !open.values.contains(where: { $0.stage == .moving }) { return .waitingForYou }
        if !counted.values.contains(where: \.started) { return .planned }
        let stageCards = Set(stages.compactMap(\.card))
        if !open.isEmpty, open.keys.allSatisfy(stageCards.contains) { return .rollingOut }
        return .inProgress
    }

    public var progress: (done: Int, all: Int, needYou: Int) {
        let all = counted.values
        return (all.filter { $0.stage == .done }.count, all.count, all.filter { $0.stage == .needsYou }.count)
    }

    /// What he should know beside the status, in the app's language (shown on the Deliverables screen only).
    public var hints: [String] { hints(locale: .current) }

    /// The language the app's strings were loaded in, which picks plural forms. Numbers follow `Locale.current` instead.
    public static var appLanguage: String { Bundle.main.preferredLocalizations.first ?? "en" }

    /// `hints`, with counts written the way `locale` writes numbers and plural forms chosen by `language`'s rules.
    public func hints(locale: Locale, language: String = Deliverable.appLanguage, settings: ProjectSettings? = nil) -> [String] {
        var found: [String] = []
        let grown = settled.map { before in counted.keys.filter { !before.contains($0) }.count } ?? 0
        if stages.isEmpty, case .test(let env) = runsIn { found.append(coreText("Runs in %@", table: "Deliverables", env)) }
        if let (s, trouble) = stuck {
            let name: String = switch s.kind {
            case .local: coreText("local", table: "Deliverables")
            case .dev: s.environment ?? s.kind.rawValue
            case .prod:
                if let env = s.environment, !env.isEmpty, !(s.usesDefaultEnvironment(settings: settings) && env == "production") { env }
                else { coreText("production", table: "Deliverables") }
            }
            switch trouble {
            case .question: found.append(coreText("The %@ stage has a question for you. Open its card to answer it.", table: "Deliverables", name))
            case .stopped: found.append(coreText("The %@ stage stopped. Open its card to see why; move it to Ready to start it again.", table: "Deliverables", name))
            case .pinsDiffer: found.append(coreText("The %@ stage would ship code you didn't approve. Choose below.", table: "Deliverables", name))
            }
        }
        for s in stages where s.decided == .skipped {
            let kind = s.kind.rawValue.prefix(1).uppercased() + s.kind.rawValue.dropFirst()
            found.append(s.reason.map { coreText("%@ skipped: %@", table: "Deliverables", kind, $0) } ?? coreText("%@ skipped: not chosen", table: "Deliverables", kind))
        }
        if acceptedAt != nil {
            guard grown > 0 else { return found }
            return found + [countText("%lld new cards since you accepted it", one: "%lld new card since you accepted it", grown, language: language, numbers: locale)]
        }
        if awaitsFix { found.append(coreText("Waiting for a fix card with the feature %@", table: "Deliverables", feature)) }
        else if grown > 0, status != .ready {
            found.append(countText("%lld new cards since it was ready", one: "%lld new card since it was ready", grown, language: language, numbers: locale))
        }
        if self.cards.isEmpty { found.append(coreText("No card has the feature %@ yet", table: "Deliverables", feature)) }
        else if stages.isEmpty, rollout == nil {
            if case .test(let env) = runsIn { found.append(coreText("Choose the %@ rollout card, or it can never be ready", table: "Deliverables", env)) }
            else { found.append(coreText("Choose the production rollout card, or it can never be ready", table: "Deliverables")) }
        }
        else if stages.isEmpty, rollout.flatMap({ counted[$0] }) == nil { found.append(coreText("The rollout card was dropped or has another feature. Choose another one", table: "Deliverables")) }
        return found
    }

    /// Where it runs, in words: production, or the test environment's name.
    public var place: String { if case .test(let env) = runsIn { env } else { "production" } }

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
        stageAsks = [:]; stoppedStages = []
        for id in stages.compactMap(\.card) {
            guard let st = dispatcher.cards[id] else { continue }
            if st.phase == .asking, let to = st.resumeTo { stageAsks[id] = to }
            if st.phase == .stopped { stoppedStages.insert(id) }
        }
    }
    fileprivate mutating func settle() { announced = true; settled = Set(counted.keys) }
}

/// Time a feature has taken so far, in seconds, split like `CycleTime`.
public struct Elapsed: Equatable, Sendable { public var total, agents, you: TimeInterval }
/// What the app records in the estimate's calibration when a deliverable is accepted.
public struct CalibrationSample: Equatable, Sendable {
    public var repo: String; public var estimated, actual: TimeInterval
    public init(repo: String, estimated: TimeInterval, actual: TimeInterval) { self.repo = repo; self.estimated = estimated; self.actual = actual }
}

/// Whole hours, or one decimal below 10 h when it is not whole, written the way `locale` writes numbers (6,5 in pt-BR).
private func hours(_ seconds: TimeInterval, _ locale: Locale) -> String {
    let h = seconds / 3600
    let f = NumberFormatter()
    f.numberStyle = .decimal
    f.locale = locale
    f.roundingMode = .halfUp
    f.minimumFractionDigits = 0
    f.maximumFractionDigits = h >= 10 ? 0 : 1
    return f.string(from: NSNumber(value: h)) ?? String(h)
}

/// One plural key (`%lld`, one/other in the catalog). The plural form follows `language`, the language the strings were
/// loaded in, so a Russian number locale never picks Russian plural rules for English text. The count is then written
/// the way `numbers` writes it (1 234 in ru_RU). The app's hook returns the catalog's plural format; with no hook,
/// English picks `one` for 1 here.
private func countText(_ key: String, one: String, _ n: Int, language: String, numbers: Locale) -> String {
    let format = CoreText.current?(key, "Deliverables") ?? (n == 1 ? one : key)
    let rules = Locale(identifier: language)
    let text = String(format: format, locale: rules, arguments: [n])
    let asLanguage = shownNumber(n, rules), asUser = shownNumber(n, numbers)
    guard asLanguage != asUser, let range = text.range(of: asLanguage) else { return text }
    return text.replacingCharacters(in: range, with: asUser)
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
    /// Deleted projects, left out of the sidebar while only Done and Discarded cards remain.
    public private(set) var hiddenProjects: Set<String> = []
    public init() {}

    private enum CodingKeys: String, CodingKey { case deliverables, features, hiddenProjects }
    /// Files saved before step 5 have no hidden projects.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        deliverables = try c.decode([Deliverable].self, forKey: .deliverables)
        features = try c.decode([String: String].self, forKey: .features)
        hiddenProjects = try c.decodeIfPresent(Set<String>.self, forKey: .hiddenProjects) ?? []
    }

    // Renaming and deleting (step 5). The cards themselves change in the store; these keep the book in step.

    /// Why the project can't be renamed: both would have a deliverable for one feature.
    public func renameProblem(project from: String, to: String) -> String? {
        for a in deliverables where same(a.project, from) {
            if deliverables.contains(where: { $0.id != a.id && same($0.project, to) && !same($0.project, from) && same($0.feature, a.feature) }) {
                return "\(to) already has a deliverable for \(a.feature), and so has \(from). Delete one of them first."
            }
        }
        return nil
    }
    public mutating func renameProject(_ from: String, to: String) {
        let to = to.trimmingCharacters(in: .whitespaces)
        for i in deliverables.indices where same(deliverables[i].project, from) { deliverables[i].project = to }
        hiddenProjects = Set(hiddenProjects.filter { !same($0, from) && !same($0, to) })
    }

    /// Why the feature can't be renamed: both would have a deliverable.
    public func renameProblem(feature from: String, in project: String, to: String) -> String? {
        let mine = deliverables.contains { same($0.project, project) && same($0.feature, from) }
        let theirs = deliverables.contains { same($0.project, project) && same($0.feature, to) && !same($0.feature, from) }
        return mine && theirs ? "\(to) already has a deliverable, and so has \(from). Delete one of them first." : nil
    }
    /// `cards` are those whose feature the book sets from now on (see `featureRenameSplit`).
    public mutating func renameFeature(_ from: String, in project: String, to: String, cards: [String]) {
        let to = to.trimmingCharacters(in: .whitespaces)
        for i in deliverables.indices where same(deliverables[i].project, project) && same(deliverables[i].feature, from) { deliverables[i].feature = to }
        for id in cards { features[id] = to }
    }

    /// Deliverables not yet accepted go; accepted ones stay as history, as Done cards do.
    public mutating func dropFeature(_ feature: String, in project: String) {
        deliverables.removeAll { same($0.project, project) && same($0.feature, feature) && $0.acceptedAt == nil }
    }
    public mutating func dropProject(_ project: String) {
        deliverables.removeAll { same($0.project, project) && $0.acceptedAt == nil }
        hiddenProjects = Set(hiddenProjects.filter { !same($0, project) }).union([project])
    }
    /// A deleted project that has open cards again shows again.
    public mutating func unhide(openProjects: Set<String>) {
        hiddenProjects = hiddenProjects.filter { h in !openProjects.contains { same($0, h) } }
    }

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
            // Step 12c: the last stage approved on its card, not in the app, still accepts the deliverable.
            let d = deliverables[i]
            if d.acceptedAt == nil, d.complaint == nil, !d.stages.isEmpty, d.stages.allSatisfy(d.passed),
               let last = d.stages.last(where: { $0.decided != .skipped }), d.approvedOnCard(last) {
                deliverables[i].settle()
                deliverables[i].acceptedAt = last.card.flatMap { dispatcher.cards[$0]?.doneAt } ?? Date()
            }
            switch deliverables[i].status {
            case .ready:
                if !deliverables[i].announced { deliverables[i].complaint = nil; deliverables[i].settle(); found.append(deliverables[i]) }
            case .accepted: break
            default: deliverables[i].announced = false; deliverables[i].finishTried = false
            }
        }
        return found
    }

    /// He approves the stage waiting for him, with what it ran. The last chosen stage accepts the deliverable.
    public mutating func approveStage(_ id: String, pins: [String], link: String?, now: Date, note: String? = nil) {
        change(id) { d in
            guard let kind = d.awaiting?.kind, let i = d.stages.firstIndex(where: { $0.kind == kind }) else { return }
            d.stages[i].decided = .approved; d.stages[i].pins = pins; d.stages[i].link = link; d.stages[i].at = now
            if let note, isStageNote(note) { d.stages[i].note = note }
            // CF-622: approving dev ends its test link.
            // CF-632: only a live link; one whose delete failed keeps its reason and Try again.
            if kind == .dev, testLinkToDeleteOnApproval(d.stages[i]) != nil { d.markTestLinkDeleting(now: now) }
            d.announced = false
            if !d.stages[(i + 1)...].contains(where: { $0.decided == nil }) { d.settle(); d.acceptedAt = now }
        }
    }

    /// He rejects the stage waiting for him (or an explicit undecided stage, such as a single-PR prod rollout).
    /// Its words become the complaint the fix-card helper works from.
    @discardableResult public mutating func rejectStage(_ id: String, text: String, stage: StageKind? = nil, now: Date) -> Bool {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var saved = false
        change(id) { d in
            // One fix at a time: a second rejection would overwrite the complaint a fix helper is already working from.
            guard !text.isEmpty, !d.hasActiveFix, let kind = stage ?? d.awaiting?.kind, let i = d.stages.firstIndex(where: { $0.kind == kind }), d.stages[i].decided == nil else { return }
            d.stages[i].decided = .rejected; d.stages[i].reason = text; d.stages[i].at = now
            d.complaint = .init(text: text, cards: Set(d.cards.filter { $0.value.stage != .dropped }.keys))
            d.announced = false; d.acceptedAt = nil
            saved = true
        }
        return saved
    }

    /// After a fix: earlier approvals and the rejection are void, and every chosen stage starts again on its new card.
    public mutating func restartStages(_ id: String, cards: [StageKind: String]) {
        change(id) { d in
            d.history += d.stages.filter { $0.decided == .approved || $0.decided == .rejected }.map { var s = $0; s.decided = .void; return s }
            d.stages = d.stages.map { s in
                guard s.decided != .skipped else { return s }
                var next = Stage(kind: s.kind, environment: s.environment, defaultEnvironment: s.defaultEnvironment, card: cards[s.kind], round: s.round + 1)
                // CF-622: the sandbox outlives the round, so its record does too (it shows stale until redeployed).
                next.testLink = s.testLink
                next.outgoingTestLinks = s.outgoingTestLinks
                return next
            }
            if let last = d.stages.last(where: { $0.decided != .skipped })?.card { d.rollout = last }
            d.complaint = nil; d.announced = false; d.acceptedAt = nil
        }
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

/// CF-278: the branch a stage fix card works on. The feature branch when there is a local stage he did not skip or the feature
/// ships as one PR per repo, so the fix lands in the same PR; nil otherwise, so the fix goes to the base branch as before.
public func stageFixBranch(_ d: Deliverable) -> String? {
    d.isSinglePR || d.stages.contains(where: { $0.kind == .local && $0.decided != .skipped }) ? featureBranch(d.feature) : nil
}
