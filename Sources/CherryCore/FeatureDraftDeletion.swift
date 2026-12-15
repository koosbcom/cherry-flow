import Foundation

/// Inputs needed to decide whether a feature draft can be deleted and what steps deletion must run.
public struct DraftDeletionContext: Equatable, Sendable {
    public var drafts: FeatureDrafts
    public var id: String
    /// What a helper is currently doing for this draft, or nil when idle.
    public var working: String?
    /// The `working` label that identifies card creation, which cannot be cancelled.
    public var creatingCards: String
    /// True while another group/draft mutation is already running.
    public var busy: Bool
    /// The current board cards, or nil when the board has not been read yet.
    public var board: [FeatureCard]?
    /// True when this draft is the one currently shown in the New Feature flow.
    public var shown: Bool
    /// True on the sample board, where deletion simulates discarding cards without POSTing to CherryAgent.
    public var sample: Bool

    public init(
        drafts: FeatureDrafts,
        id: String,
        working: String? = nil,
        creatingCards: String = "Creating the cards",
        busy: Bool = false,
        board: [FeatureCard]? = nil,
        shown: Bool = false,
        sample: Bool = false
    ) {
        self.drafts = drafts
        self.id = id
        self.working = working
        self.creatingCards = creatingCards
        self.busy = busy
        self.board = board
        self.shown = shown
        self.sample = sample
    }
}

/// Open cards created by `draft` that are still on `board`, in board order.
/// Matches `FeatureCard.id` (Cherry Flow's `CF-n` id) only, and omits cards in Done or Discarded or missing from the board
/// so `Store.discard` never fails on an unknown id and never matches another card by `shortLink`.
public func draftCardsToDiscard(_ draft: FeatureDraft, board: [FeatureCard]) -> [String] {
    guard !draft.created.isEmpty else { return [] }
    let created = Set(draft.created.values)
    var seen = Set<String>()
    return board.compactMap { card in
        guard created.contains(card.id),
              ![.done, .dropped].contains(card.seen.stage),
              seen.insert(card.id).inserted
        else { return nil }
        return card.id
    }
}

/// Why a draft cannot be deleted right now.
public enum DraftDeletionRefusal: Equatable, Hashable, Sendable, Error {
    case noSuchDraft
    case creatingCards
    case busy
    case boardUnread
}

/// User-facing explanation for a deletion refusal.
public func refusalText(_ refusal: DraftDeletionRefusal) -> String {
    switch refusal {
    case .noSuchDraft:
        coreText("This draft is already gone.", table: "Feature")
    case .creatingCards:
        coreText("Wait until the cards finish being created.", table: "Feature")
    case .busy:
        coreText("Something is being changed already.", table: "Feature")
    case .boardUnread:
        coreText("The board has not been read yet.", table: "Feature")
    }
}

/// Whether deleting the draft is allowed, together with the open cards to discard and confirmation text.
public enum DraftDeletionCheck: Equatable, Sendable {
    case allowed(cards: [String], message: String)
    case refused(DraftDeletionRefusal)
}

/// Decides whether the draft named in `ctx` can be deleted right now, how many open cards would go to Discarded,
/// and what the confirmation dialog should say.
public func draftDeletionCheck(_ ctx: DraftDeletionContext) -> DraftDeletionCheck {
    guard let draft = ctx.drafts.draft(ctx.id) else { return .refused(.noSuchDraft) }
    if let working = ctx.working, working == ctx.creatingCards { return .refused(.creatingCards) }
    if ctx.busy { return .refused(.busy) }
    let cards: [String]
    if draft.created.isEmpty {
        cards = []
    } else if let board = ctx.board {
        cards = draftCardsToDiscard(draft, board: board)
    } else {
        return .refused(.boardUnread)
    }
    return .allowed(cards: cards, message: draftDeletionMessage(cards: cards.count))
}

/// Confirmation body for deleting a draft, with or without open cards on the board.
public func draftDeletionMessage(cards: Int) -> String {
    if cards <= 0 {
        return coreText("Its answers and the copies of its files are gone for good. This can't be undone.", table: "Feature")
    }
    return countText(
        "Its %lld open cards go to Discarded on the board. The draft is gone for good; this can't be undone.",
        one: "Its %lld open card goes to Discarded on the board. The draft is gone for good; this can't be undone.",
        table: "Feature",
        count: cards,
        Int64(cards)
    )
}

/// Status banner text after deleting a draft, matching `discardGroup`'s three outcomes.
public func draftDeletedText(title: String, cards: Int, sample: Bool) -> String {
    if sample {
        return countText(
            "Sample board: %@ would be deleted, %lld cards discarded",
            one: "Sample board: %@ would be deleted, %lld card discarded",
            table: "Feature",
            count: cards,
            title, Int64(cards)
        )
    }
    if cards <= 0 {
        return coreText("%@ deleted", table: "Feature", title)
    }
    return countText(
        "%@ deleted: %lld cards moved to Discarded",
        one: "%@ deleted: %lld card moved to Discarded",
        table: "Feature",
        count: cards,
        title, Int64(cards)
    )
}

/// Ordered side-effect steps for deleting a draft.
public enum DraftDeletionStep: Equatable, Sendable {
    case cancelHelper
    case discard([String])
    case markDiscarded([String])
    case saveDrafts
    case deleteFiles
    case clearState
    case closeFlow
}

/// Builds the ordered step list for deleting a draft, or returns why deletion is refused.
public func draftDeletionSteps(_ ctx: DraftDeletionContext) -> Result<[DraftDeletionStep], DraftDeletionRefusal> {
    let cards: [String]
    switch draftDeletionCheck(ctx) {
    case .refused(let refusal):
        return .failure(refusal)
    case .allowed(let found, _):
        cards = found
    }
    var steps: [DraftDeletionStep] = []
    if ctx.working != nil { steps.append(.cancelHelper) }
    if !cards.isEmpty, !ctx.sample { steps.append(.discard(cards)) }
    if !cards.isEmpty { steps.append(.markDiscarded(cards)) }
    steps.append(.saveDrafts)
    steps.append(.deleteFiles)
    steps.append(.clearState)
    if ctx.shown { steps.append(.closeFlow) }
    return .success(steps)
}

/// Side effects executed by `runDraftDeletion`, one method per `DraftDeletionStep`,
/// plus `currentDrafts` so `saveDrafts` removes only the target draft from the live collection after `await discard`.
@MainActor
public protocol DraftDeletionEffects {
    var currentDrafts: FeatureDrafts { get }
    func cancelHelper()
    func discard(_ cards: [String]) async -> String?
    func markDiscarded(_ cards: [String])
    func save(_ drafts: FeatureDrafts) throws
    func deleteFiles() throws
    func clearState()
    func closeFlow()
}

/// Re-checks `ctx`, executes the planned deletion steps in order, and stops on the first error.
/// If `discard` fails, drafts are not saved and files/state are untouched so the draft keeps its card record.
@MainActor
public func runDraftDeletion(_ ctx: DraftDeletionContext, effects: any DraftDeletionEffects) async -> String? {
    let steps: [DraftDeletionStep]
    switch draftDeletionSteps(ctx) {
    case .failure(let refusal):
        return refusalText(refusal)
    case .success(let planned):
        steps = planned
    }

    for step in steps {
        switch step {
        case .cancelHelper:
            effects.cancelHelper()
        case .discard(let ids):
            if let error = await effects.discard(ids) {
                return error
            }
        case .markDiscarded(let ids):
            effects.markDiscarded(ids)
        case .saveDrafts:
            var updated = effects.currentDrafts
            updated.remove(ctx.id)
            do {
                try effects.save(updated)
            } catch {
                return coreText("The draft could not be removed: %@", table: "Feature", error.localizedDescription)
            }
        case .deleteFiles:
            do {
                try effects.deleteFiles()
            } catch {
                return coreText("The draft's files could not be removed: %@", table: "Feature", error.localizedDescription)
            }
        case .clearState:
            effects.clearState()
        case .closeFlow:
            effects.closeFlow()
        }
    }
    return nil
}

extension FeatureDrafts {
    /// Applies a helper reply only if the draft still exists and its revision matches.
    /// Because Swift task cancellation is cooperative, removing the draft guarantees a late reply cannot bring it back.
    @discardableResult
    public mutating func apply(_ reply: FeatureReply, to id: String, revision: Int, now: Date) -> Bool {
        guard var draft = draft(id) else { return false }
        let applied = draft.apply(reply, revision: revision, now: now)
        if applied { save(draft) }
        return applied
    }
}
