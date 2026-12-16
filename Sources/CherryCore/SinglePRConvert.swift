import Foundation

// Turns a deliverable that was locked with one PR per task into the single PR mode (CF-274, CF-275, CF-277) while it runs:
// its unfinished tasks move to the feature branch, and its production stage card is replaced by the single PR one, which
// merges one PR per repo after his approval. Cards already started keep the base they started on: the dispatcher reads
// `Base:` only when a card starts, so their open PRs have to be moved to the branch by hand.

/// Why a deliverable can't be converted now.
public enum SinglePRConversionProblem: Error, Equatable, Sendable {
    case alreadySinglePR
    case accepted
    /// Made before step 8: a single rollout card, no stages.
    case noStages
    /// A local stage works with promote cards, which the single PR mode replaces; not handled here.
    case localStage
    /// No production stage left to replace: none, skipped, or without a card.
    case noProdStage
    /// Its production stage card has started or been decided, so it can't be swapped.
    case prodStarted
    /// An unfinished task whose description is not on the board, so its `Base:` line can't be written.
    case unreadable(card: String)
}

/// What converting a deliverable to the single PR mode changes on the board.
public struct SinglePRConversion: Equatable, Sendable {
    /// The feature branch every task goes to.
    public var branch: String
    /// Card id to its new description, only for the cards that change.
    public var descs: [String: String]
    /// Unfinished tasks already started: their PRs stay on the base they started on until moved by hand.
    public var started: [String]
    /// The production stage card to discard.
    public var discard: String
    /// Its replacement: the single PR production stage card.
    public var prod: CardDraft
}

/// The changes that turn `d` into a single PR deliverable, or why not. `descs` holds the board's card descriptions by id.
public func singlePRConversion(_ d: Deliverable, descs: [String: String], settings: ProjectSettings?) -> Result<SinglePRConversion, SinglePRConversionProblem> {
    if d.isSinglePR { return .failure(.alreadySinglePR) }
    if d.acceptedAt != nil { return .failure(.accepted) }
    if d.stages.isEmpty { return .failure(.noStages) }
    if d.stages.contains(where: { $0.kind == .local && $0.decided != .skipped }) { return .failure(.localStage) }
    guard let prod = d.stages.last(where: { $0.kind == .prod && $0.decided != .skipped }), let old = prod.card else { return .failure(.noProdStage) }
    if prod.decided != nil || d.cards[old]?.started == true || d.cards[old]?.stage == .done { return .failure(.prodStarted) }

    let stageCards = Set(d.stages.compactMap(\.card) + d.history.compactMap(\.card))
    let tasks = d.cards.filter { !stageCards.contains($0.key) && $0.value.stage != .dropped }.keys
        .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    let open = tasks.filter { d.cards[$0]?.stage != .done }
    if let missing = open.first(where: { descs[$0] == nil }) { return .failure(.unreadable(card: missing)) }

    // A branch some card already names wins, as in the app's single PR sync; else the feature's own.
    let branch = singlePRPlannedBranch(tasks.compactMap { descs[$0] }) ?? featureBranch(d.feature)
    var changed: [String: String] = [:]
    for id in open {
        guard let desc = descs[id] else { continue }
        let next = settingBase(desc, to: branch)
        if next != desc { changed[id] = next }
    }

    // The repo with the most tasks hosts the stage card; a tie goes to the first name, as restartStages does.
    let repoOf = Dictionary(uniqueKeysWithValues: tasks.compactMap { id in descs[id].flatMap(repoLine).map { (id, $0) } })
    let repos = Array(Set(repoOf.values)).sorted()
    let main = repos.max { a, b in
        let ca = repoOf.values.filter { $0 == a }.count, cb = repoOf.values.filter { $0 == b }.count
        return ca != cb ? ca < cb : a > b
    } ?? ""
    let draft = DeliverableDraft(feature: d.feature, name: d.name, promise: d.promise, scenarios: d.scenarios,
                                 stages: [StageChoice(kind: .prod, on: true, reason: nil, environment: prod.environment)], singlePR: true)
    // In single PR mode production waits for the tasks, never for dev (CF-275).
    guard let card = stageAndPromoteCards(draft, project: d.project, settings: settings, repos: repos, main: main, after: tasks, firstRef: 1, branch: branch)
        .first(where: { $0.stage == .prod }) else { return .failure(.noProdStage) }
    return .success(SinglePRConversion(branch: branch, descs: changed, started: open.filter { d.cards[$0]?.started == true },
                                       discard: old, prod: card))
}

extension Deliverable {
    /// After the conversion's cards were written: the mode is on, and `prodCard` is its production stage and rollout card.
    public mutating func convertToSinglePR(prodCard: String) {
        singlePR = true
        if let i = stages.lastIndex(where: { $0.kind == .prod && $0.decided != .skipped }) { stages[i].card = prodCard }
        rollout = prodCard
    }
}

// The words on the deliverable panel, table SinglePRConvert.

/// The button that starts the conversion.
public func singlePRConvertButton() -> String { coreText("Convert to single PR…", table: "SinglePRConvert") }

/// The confirmation's title.
public func singlePRConvertTitle(_ name: String) -> String { coreText("Ship %@ as one PR per repo?", table: "SinglePRConvert", name) }

/// The confirmation's button.
public func singlePRConvertConfirm() -> String { coreText("Convert", table: "SinglePRConvert") }

/// Why the button is off.
public func singlePRConvertProblemText(_ p: SinglePRConversionProblem) -> String {
    switch p {
    case .alreadySinglePR: coreText("This deliverable already ships as one PR per repo.", table: "SinglePRConvert")
    case .accepted: coreText("This deliverable is already accepted.", table: "SinglePRConvert")
    case .noStages: coreText("This deliverable has no stages, so there is no production stage to replace.", table: "SinglePRConvert")
    case .localStage: coreText("A deliverable with a local stage can't be converted here.", table: "SinglePRConvert")
    case .noProdStage: coreText("There is no production stage card to replace.", table: "SinglePRConvert")
    case .prodStarted: coreText("Its production stage has already started, so it can't be replaced.", table: "SinglePRConvert")
    case .unreadable(let card): coreText("The description of card %@ is not on the board yet. Try again in a moment.", table: "SinglePRConvert", card)
    }
}

/// What the conversion will do, one line each, for the confirmation. `titles` gives card titles by id.
public func singlePRConvertSummary(_ c: SinglePRConversion, titles: [String: String]) -> String {
    var lines = [coreText("Every unfinished task builds on %@, and nothing reaches the base branch before the production rollout.", table: "SinglePRConvert", c.branch),
                 coreText("The production stage card is replaced by one that merges one PR per repo after you approve it.", table: "SinglePRConvert")]
    if !c.started.isEmpty {
        let names = c.started.map { id in titles[id].map { "\($0) (\(id))" } ?? id }.joined(separator: ", ")
        lines.append(coreText("Already started, so their PRs stay on their base until you move them to %@: %@", table: "SinglePRConvert", c.branch, names))
    }
    return lines.joined(separator: "\n")
}

/// Said when it is done.
public func singlePRConvertDone(_ name: String) -> String { coreText("%@ now ships as one PR per repo.", table: "SinglePRConvert", name) }

/// Said when a write failed. `why` is CherryAgent's answer.
public func singlePRConvertFailed(_ why: String) -> String { coreText("The conversion stopped: %@", table: "SinglePRConvert", why) }

/// Said when the deliverable was converted but some descriptions were not written.
public func singlePRConvertPartial(_ cards: [String]) -> String {
    coreText("Converted, but these cards still need the Base line: %@", table: "SinglePRConvert", cards.joined(separator: ", "))
}
