import Foundation
import Synchronization
import Testing
@testable import CherryCore

@MainActor
private final class RecordingEffects: DraftDeletionEffects {
    var drafts: FeatureDrafts
    var log: [String] = []
    var discarded: [[String]] = []
    var markedDiscarded: [[String]] = []
    var saved: FeatureDrafts?
    var discardError: String?
    var saveError: Error?
    var deleteFilesError: Error?
    var onDiscard: (() async -> Void)?
    var onSave: ((FeatureDrafts) throws -> Void)?

    init(drafts: FeatureDrafts = FeatureDrafts()) {
        self.drafts = drafts
    }

    var currentDrafts: FeatureDrafts { drafts }

    func cancelHelper() {
        log.append("cancelHelper")
    }

    func discard(_ cards: [String]) async -> String? {
        log.append("discard:\(cards.joined(separator: ","))")
        discarded.append(cards)
        if let onDiscard { await onDiscard() }
        return discardError
    }

    func markDiscarded(_ cards: [String]) {
        log.append("markDiscarded:\(cards.joined(separator: ","))")
        markedDiscarded.append(cards)
    }

    func save(_ drafts: FeatureDrafts) throws {
        log.append("saveDrafts")
        if let saveError { throw saveError }
        if let onSave { try onSave(drafts) }
        self.drafts = drafts
        saved = drafts
    }

    func deleteFiles() throws {
        log.append("deleteFiles")
        if let deleteFilesError { throw deleteFilesError }
    }

    func clearState() {
        log.append("clearState")
    }

    func closeFlow() {
        log.append("closeFlow")
    }
}

private struct SaveFailure: LocalizedError {
    var errorDescription: String? { "disk full" }
}

private struct DeleteFilesFailure: LocalizedError {
    var errorDescription: String? { "permission denied" }
}

private func makeDraft(
    id: String = "draft-1",
    project: String = "Storefront",
    description: String = "Saved cart",
    created: [String: String] = [:],
    archivedAt: Date? = nil
) -> FeatureDraft {
    var d = FeatureDraft(id: id, project: project, description: description, at: noon)
    if !created.isEmpty {
        d.markCreated(created, now: noon)
    }
    d.archivedAt = archivedAt
    return d
}

private func makeBoard(_ stages: [(String, CardStage)]) -> [FeatureCard] {
    stages.map { id, stage in
        FeatureCard(
            id: id,
            project: "Storefront",
            feature: "Saved cart",
            seen: SeenCard(title: id, shortLink: id, stage: stage, started: stage != .resting)
        )
    }
}

@Suite struct FeatureDraftDeletionTests {
    static let creatingCardsLabel = "Creating the cards"

    @Test("S3 only open cards on the board are counted")
    func onlyOpenCardsCounted() {
        let draft = makeDraft(created: [
            "D1": "CF-10",
            "D2": "CF-11",
            "D3": "CF-12",
            "D4": "CF-13",
        ])
        let board = makeBoard([
            ("CF-10", .moving),
            ("CF-11", .done),
            ("CF-12", .dropped),
            ("CF-99", .resting),
        ])
        #expect(draftCardsToDiscard(draft, board: board) == ["CF-10"])

        var drafts = FeatureDrafts()
        drafts.save(draft)
        let ctx = DraftDeletionContext(
            drafts: drafts,
            id: draft.id,
            working: nil,
            creatingCards: Self.creatingCardsLabel,
            busy: false,
            board: board,
            shown: false,
            sample: false
        )
        #expect(draftDeletionCheck(ctx) == .allowed(cards: ["CF-10"], message: draftDeletionMessage(cards: 1)))

        let openStages = makeBoard([
            ("CF-10", .resting),
            ("CF-11", .needsYou),
            ("CF-12", .done),
            ("CF-13", .dropped),
        ])
        #expect(draftCardsToDiscard(draft, board: openStages) == ["CF-10", "CF-11"])

        // F1: matching must compare created ids against FeatureCard.id only, never seen.shortLink.
        let single = makeDraft(created: ["D1": "CF-10"])
        let divergentBoard = [
            FeatureCard(
                id: "CF-11",
                project: "Storefront",
                feature: "Other feature",
                seen: SeenCard(title: "Unrelated card", shortLink: "CF-10", stage: .moving, started: true)
            ),
        ]
        #expect(draftCardsToDiscard(single, board: divergentBoard) == [])
    }

    @Test("S3 a created card missing from the board does not block deletion")
    @MainActor
    func missingBoardCardDoesNotBlockDeletion() async {
        let draft = makeDraft(created: ["D1": "CF-40"])
        var drafts = FeatureDrafts()
        drafts.save(draft)
        let ctx = DraftDeletionContext(
            drafts: drafts,
            id: draft.id,
            working: nil,
            creatingCards: Self.creatingCardsLabel,
            busy: false,
            board: [],
            shown: false,
            sample: false
        )

        #expect(draftCardsToDiscard(draft, board: []) == [])
        #expect(draftDeletionCheck(ctx) == .allowed(cards: [], message: draftDeletionMessage(cards: 0)))
        #expect(draftDeletionSteps(ctx) == .success([.saveDrafts, .deleteFiles, .clearState]))

        let fx = RecordingEffects(drafts: drafts)
        let error = await runDraftDeletion(ctx, effects: fx)
        #expect(error == nil)
        #expect(fx.discarded.isEmpty)
        #expect(fx.markedDiscarded.isEmpty)
        #expect(fx.saved?.draft(draft.id) == nil)
        #expect(fx.log == ["saveDrafts", "deleteFiles", "clearState"])
    }

    @Test("S3 check refuses busy, boardUnread (with cards) and noSuchDraft, each with its text")
    @MainActor
    func refusesBusyBoardUnreadAndNoSuchDraft() async {
        let withCards = makeDraft(id: "with-cards", created: ["D1": "CF-20"])
        let withoutCards = makeDraft(id: "without-cards")
        var drafts = FeatureDrafts()
        drafts.save(withCards)
        drafts.save(withoutCards)

        // busy
        let busyCtx = DraftDeletionContext(
            drafts: drafts,
            id: withCards.id,
            working: nil,
            creatingCards: Self.creatingCardsLabel,
            busy: true,
            board: makeBoard([("CF-20", .moving)]),
            shown: false,
            sample: false
        )
        #expect(draftDeletionCheck(busyCtx) == .refused(.busy))
        #expect(draftDeletionSteps(busyCtx) == .failure(.busy))
        #expect(refusalText(.busy) == "Something is being changed already.")
        let busyFx = RecordingEffects(drafts: drafts)
        #expect(await runDraftDeletion(busyCtx, effects: busyFx) == "Something is being changed already.")
        #expect(busyFx.log.isEmpty)

        // boardUnread when draft has created cards
        let unreadCtx = DraftDeletionContext(
            drafts: drafts,
            id: withCards.id,
            working: nil,
            creatingCards: Self.creatingCardsLabel,
            busy: false,
            board: nil,
            shown: false,
            sample: false
        )
        #expect(draftDeletionCheck(unreadCtx) == .refused(.boardUnread))
        #expect(draftDeletionSteps(unreadCtx) == .failure(.boardUnread))
        #expect(refusalText(.boardUnread) == "The board has not been read yet.")
        let unreadFx = RecordingEffects(drafts: drafts)
        #expect(await runDraftDeletion(unreadCtx, effects: unreadFx) == "The board has not been read yet.")
        #expect(unreadFx.log.isEmpty)

        // boardUnread does not block a draft with no created cards
        let noCardsUnreadCtx = DraftDeletionContext(
            drafts: drafts,
            id: withoutCards.id,
            working: nil,
            creatingCards: Self.creatingCardsLabel,
            busy: false,
            board: nil,
            shown: false,
            sample: false
        )
        #expect(draftDeletionCheck(noCardsUnreadCtx) == .allowed(cards: [], message: draftDeletionMessage(cards: 0)))

        // noSuchDraft
        let missingCtx = DraftDeletionContext(
            drafts: drafts,
            id: "missing-draft",
            working: nil,
            creatingCards: Self.creatingCardsLabel,
            busy: false,
            board: [],
            shown: false,
            sample: false
        )
        #expect(draftDeletionCheck(missingCtx) == .refused(.noSuchDraft))
        #expect(draftDeletionSteps(missingCtx) == .failure(.noSuchDraft))
        #expect(refusalText(.noSuchDraft) == "This draft is already gone.")
        let missingFx = RecordingEffects(drafts: drafts)
        #expect(await runDraftDeletion(missingCtx, effects: missingFx) == "This draft is already gone.")
        #expect(missingFx.log.isEmpty)
    }

    @Test("S5 check refuses creatingCards; other work is allowed and cancelHelper comes first")
    @MainActor
    func creatingCardsRefusedOtherWorkCancelsHelperFirst() async {
        let draft = makeDraft(id: "draft-work")
        var drafts = FeatureDrafts()
        drafts.save(draft)

        let creatingCtx = DraftDeletionContext(
            drafts: drafts,
            id: draft.id,
            working: Self.creatingCardsLabel,
            creatingCards: Self.creatingCardsLabel,
            busy: false,
            board: [],
            shown: false,
            sample: false
        )
        #expect(draftDeletionCheck(creatingCtx) == .refused(.creatingCards))
        #expect(draftDeletionSteps(creatingCtx) == .failure(.creatingCards))
        #expect(refusalText(.creatingCards) == "Wait until the cards finish being created.")
        let creatingFx = RecordingEffects(drafts: drafts)
        #expect(await runDraftDeletion(creatingCtx, effects: creatingFx) == "Wait until the cards finish being created.")
        #expect(creatingFx.log.isEmpty)

        let otherWorkCtx = DraftDeletionContext(
            drafts: drafts,
            id: draft.id,
            working: "Writing the cards",
            creatingCards: Self.creatingCardsLabel,
            busy: false,
            board: [],
            shown: false,
            sample: false
        )
        #expect(draftDeletionCheck(otherWorkCtx) == .allowed(cards: [], message: draftDeletionMessage(cards: 0)))
        #expect(draftDeletionSteps(otherWorkCtx) == .success([.cancelHelper, .saveDrafts, .deleteFiles, .clearState]))

        let fx = RecordingEffects(drafts: drafts)
        #expect(await runDraftDeletion(otherWorkCtx, effects: fx) == nil)
        #expect(fx.log == ["cancelHelper", "saveDrafts", "deleteFiles", "clearState"])
    }

    @Test("S3 sample skips discard but keeps markDiscarded")
    @MainActor
    func sampleSkipsDiscardKeepsMarkDiscarded() async {
        let draft = makeDraft(created: ["D1": "CF-10", "D2": "CF-11"])
        var drafts = FeatureDrafts()
        drafts.save(draft)
        let board = makeBoard([("CF-10", .moving), ("CF-11", .resting)])
        let ctx = DraftDeletionContext(
            drafts: drafts,
            id: draft.id,
            working: nil,
            creatingCards: Self.creatingCardsLabel,
            busy: false,
            board: board,
            shown: false,
            sample: true
        )

        #expect(draftDeletionSteps(ctx) == .success([
            .markDiscarded(["CF-10", "CF-11"]),
            .saveDrafts,
            .deleteFiles,
            .clearState,
        ]))

        let fx = RecordingEffects(drafts: drafts)
        #expect(await runDraftDeletion(ctx, effects: fx) == nil)
        #expect(fx.discarded.isEmpty)
        #expect(fx.markedDiscarded == [["CF-10", "CF-11"]])
        #expect(fx.log == ["markDiscarded:CF-10,CF-11", "saveDrafts", "deleteFiles", "clearState"])
    }

    @Test("S3 discard runs before save and a refused discard changes nothing")
    @MainActor
    func discardBeforeSaveAndRefusedDiscardChangesNothing() async {
        let draft = makeDraft(created: ["D1": "CF-10", "D2": "CF-11"])
        var drafts = FeatureDrafts()
        drafts.save(draft)
        let board = makeBoard([("CF-10", .moving), ("CF-11", .needsYou)])
        let ctx = DraftDeletionContext(
            drafts: drafts,
            id: draft.id,
            working: nil,
            creatingCards: Self.creatingCardsLabel,
            busy: false,
            board: board,
            shown: true,
            sample: false
        )

        // Successful run: discard -> markDiscarded -> saveDrafts -> deleteFiles -> clearState -> closeFlow
        let okFx = RecordingEffects(drafts: drafts)
        #expect(await runDraftDeletion(ctx, effects: okFx) == nil)
        #expect(okFx.log == [
            "discard:CF-10,CF-11",
            "markDiscarded:CF-10,CF-11",
            "saveDrafts",
            "deleteFiles",
            "clearState",
            "closeFlow",
        ])

        // F2: a concurrent draft saved while `await discard` is running is preserved when `saveDrafts` removes only `ctx.id`.
        let concurrentDraft = makeDraft(id: "draft-concurrent", description: "Added during discard")
        let concurrentFx = RecordingEffects(drafts: drafts)
        concurrentFx.onDiscard = {
            await Task.yield()
            concurrentFx.drafts.save(concurrentDraft)
        }
        #expect(await runDraftDeletion(ctx, effects: concurrentFx) == nil)
        #expect(concurrentFx.saved?.draft(draft.id) == nil)
        #expect(concurrentFx.saved?.draft(concurrentDraft.id) == concurrentDraft)

        // Refused discard: stops immediately; nothing is marked, saved, deleted, cleared, or closed
        let failFx = RecordingEffects(drafts: drafts)
        failFx.discardError = "Not deleted. CherryAgent is offline."
        let error = await runDraftDeletion(ctx, effects: failFx)
        #expect(error == "Not deleted. CherryAgent is offline.")
        #expect(failFx.log == ["discard:CF-10,CF-11"])
        #expect(failFx.markedDiscarded.isEmpty)
        #expect(failFx.saved == nil)

        // Save error: stops before deleteFiles, clearState, closeFlow
        let saveFailFx = RecordingEffects(drafts: drafts)
        saveFailFx.saveError = SaveFailure()
        let saveErr = await runDraftDeletion(ctx, effects: saveFailFx)
        #expect(saveErr == "The draft could not be removed: disk full")
        #expect(saveFailFx.log == ["discard:CF-10,CF-11", "markDiscarded:CF-10,CF-11", "saveDrafts"])

        // F3: deleteFiles error stops before clearState and closeFlow
        let filesFailFx = RecordingEffects(drafts: drafts)
        filesFailFx.deleteFilesError = DeleteFilesFailure()
        let filesErr = await runDraftDeletion(ctx, effects: filesFailFx)
        #expect(filesErr == "The draft's files could not be removed: permission denied")
        #expect(filesFailFx.log == ["discard:CF-10,CF-11", "markDiscarded:CF-10,CF-11", "saveDrafts", "deleteFiles"])
    }

    @Test("S1 active and archived drafts without cards")
    @MainActor
    func activeAndArchivedDraftsRemovedFromDisk() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cf254-drafts-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = featureDraftsFile(folder: dir, board: "TestBoard")

        let activeDraft = makeDraft(id: "active-1", description: "Active feature")
        let archivedDraft = makeDraft(id: "archived-1", description: "Archived feature", archivedAt: ago(120))
        var initial = FeatureDrafts()
        initial.save(activeDraft)
        initial.save(archivedDraft)
        try saveFeatureDrafts(initial, to: file)

        // Delete active draft
        let fx1 = RecordingEffects(drafts: initial)
        fx1.onSave = { try saveFeatureDrafts($0, to: file) }
        let ctx1 = DraftDeletionContext(
            drafts: initial,
            id: activeDraft.id,
            working: nil,
            creatingCards: Self.creatingCardsLabel,
            busy: false,
            board: nil,
            shown: false,
            sample: false
        )
        #expect(await runDraftDeletion(ctx1, effects: fx1) == nil)
        let afterActive = try loadFeatureDrafts(from: file, now: noon).drafts
        #expect(afterActive.draft(activeDraft.id) == nil)
        #expect(afterActive.draft(archivedDraft.id) == archivedDraft)

        // Delete archived draft
        let fx2 = RecordingEffects(drafts: afterActive)
        fx2.onSave = { try saveFeatureDrafts($0, to: file) }
        let ctx2 = DraftDeletionContext(
            drafts: afterActive,
            id: archivedDraft.id,
            working: nil,
            creatingCards: Self.creatingCardsLabel,
            busy: false,
            board: nil,
            shown: false,
            sample: false
        )
        #expect(await runDraftDeletion(ctx2, effects: fx2) == nil)
        let afterArchived = try loadFeatureDrafts(from: file, now: noon).drafts
        #expect(afterArchived.draft(archivedDraft.id) == nil)
        #expect(afterArchived.active.isEmpty)
        #expect(afterArchived.archived.isEmpty)
    }

    @Test("S2 an open draft ends with closeFlow")
    @MainActor
    func openDraftEndsWithCloseFlow() async {
        let draft = makeDraft(id: "open-draft")
        var drafts = FeatureDrafts()
        drafts.save(draft)

        let openCtx = DraftDeletionContext(
            drafts: drafts,
            id: draft.id,
            working: nil,
            creatingCards: Self.creatingCardsLabel,
            busy: false,
            board: [],
            shown: true,
            sample: false
        )
        #expect(draftDeletionSteps(openCtx) == .success([.saveDrafts, .deleteFiles, .clearState, .closeFlow]))

        let openFx = RecordingEffects(drafts: drafts)
        #expect(await runDraftDeletion(openCtx, effects: openFx) == nil)
        #expect(openFx.log == ["saveDrafts", "deleteFiles", "clearState", "closeFlow"])

        let closedCtx = DraftDeletionContext(
            drafts: drafts,
            id: draft.id,
            working: nil,
            creatingCards: Self.creatingCardsLabel,
            busy: false,
            board: [],
            shown: false,
            sample: false
        )
        #expect(draftDeletionSteps(closedCtx) == .success([.saveDrafts, .deleteFiles, .clearState]))
    }

    @Test("S5 a late reply does not bring the draft back")
    @MainActor
    func lateReplyDoesNotBringDraftBack() async throws {
        let draft = makeDraft(id: "running-draft")
        var drafts = FeatureDrafts()
        drafts.save(draft)

        // Sanity check: before deletion, the reply would be applied at the draft's revision
        var before = drafts
        let appliedBefore = before.apply(.started(feature: "Saved cart", size: .small), to: draft.id, revision: draft.revision, now: noon)
        #expect(appliedBefore)
        #expect(before.draft(draft.id)?.deliverable.feature == "Saved cart")

        let ctx = DraftDeletionContext(
            drafts: drafts,
            id: draft.id,
            working: "Asking the interviewer",
            creatingCards: Self.creatingCardsLabel,
            busy: false,
            board: nil,
            shown: true,
            sample: false
        )
        let fx = RecordingEffects(drafts: drafts)
        #expect(await runDraftDeletion(ctx, effects: fx) == nil)
        #expect(fx.log.first == "cancelHelper")

        var after = try #require(fx.saved)
        #expect(after.draft(draft.id) == nil)

        // A late helper reply arriving after cancellation/deletion must not restore the draft
        let applied = after.apply(.started(feature: "Saved cart", size: .small), to: draft.id, revision: draft.revision, now: noon)
        #expect(!applied)
        #expect(after.draft(draft.id) == nil)
        #expect(after.active.isEmpty)
    }

    @Test("S2 deleteFeatureFileFolder removes the folder")
    func deleteFeatureFileFolderRemovesFolder() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("cf254-files-\(UUID().uuidString)")
        defer {
            try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: base.appendingPathComponent("feature-files").path)
            try? fm.removeItem(at: base)
        }

        // Absent parent and absent folder must not throw
        try deleteFeatureFileFolder(base: base, draft: "never-existed")

        let target = featureFileFolder(base: base, draft: "draft-1")
        let other = featureFileFolder(base: base, draft: "draft-2")
        try fm.createDirectory(at: target, withIntermediateDirectories: true)
        try fm.createDirectory(at: other, withIntermediateDirectories: true)
        try Data("brief".utf8).write(to: target.appendingPathComponent("brief.pdf"))
        try Data("keep".utf8).write(to: other.appendingPathComponent("keep.pdf"))

        #expect(fm.fileExists(atPath: target.path))
        try deleteFeatureFileFolder(base: base, draft: "draft-1")
        #expect(!fm.fileExists(atPath: target.path))
        #expect(fm.fileExists(atPath: other.appendingPathComponent("keep.pdf").path))

        // Calling again when already absent must not throw
        try deleteFeatureFileFolder(base: base, draft: "draft-1")

        // F4: an inaccessible parent directory must throw rather than silently succeeding
        let parent = base.appendingPathComponent("feature-files")
        try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: parent.path)
        do {
            try deleteFeatureFileFolder(base: base, draft: "draft-2")
            // Only root bypasses chmod 000; otherwise this must have thrown.
            Issue.record("Expected deleteFeatureFileFolder to throw when parent directory is inaccessible")
        } catch {
            // Expected permission error
        }
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: parent.path)
        #expect(fm.fileExists(atPath: other.appendingPathComponent("keep.pdf").path))
    }

    @Test("S3 confirmation and result texts")
    func confirmationAndResultTexts() {
        #expect(draftDeletionMessage(cards: 0) == "Its answers and the copies of its files are gone for good. This can't be undone.")
        #expect(draftDeletionMessage(cards: 1) == "Its 1 open card goes to Discarded on the board. The draft is gone for good; this can't be undone.")
        #expect(draftDeletionMessage(cards: 2) == "Its 2 open cards go to Discarded on the board. The draft is gone for good; this can't be undone.")

        #expect(draftDeletedText(title: "Saved cart", cards: 0, sample: false) == "Saved cart deleted")
        #expect(draftDeletedText(title: "Saved cart", cards: 1, sample: false) == "Saved cart deleted: 1 card moved to Discarded")
        #expect(draftDeletedText(title: "Saved cart", cards: 2, sample: false) == "Saved cart deleted: 2 cards moved to Discarded")
        #expect(draftDeletedText(title: "Saved cart", cards: 2, sample: true) == "Sample board: Saved cart would be deleted, 2 cards discarded")
        #expect(draftDeletedText(title: "Saved cart", cards: 0, sample: true) == "Sample board: Saved cart would be deleted, 0 cards discarded")
    }

    @Test("CF-254 every draft deletion string goes through coreText and exists in Feature.xcstrings")
    @MainActor
    func allKeysInFeatureCatalog() async throws {
        let url = packageRoot.appendingPathComponent("Sources/CherryFlow/Resources/Feature.xcstrings")
        let root = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        let catalogKeys = Set((root?["strings"] as? [String: Any])?.keys ?? Dictionary<String, Any>().keys)

        let seen = Mutex<[String]>([])
        let hook: CoreTextHook = { key, table in
            #expect(table == "Feature")
            seen.withLock { $0.append(key) }
            return "PT:" + key
        }

        let results = withCoreText(hook) {
            [
                refusalText(.noSuchDraft),
                refusalText(.creatingCards),
                refusalText(.busy),
                refusalText(.boardUnread),
                draftDeletionMessage(cards: 0),
                draftDeletionMessage(cards: 2),
                draftDeletedText(title: "Saved cart", cards: 0, sample: false),
                draftDeletedText(title: "Saved cart", cards: 2, sample: false),
                draftDeletedText(title: "Saved cart", cards: 2, sample: true),
            ]
        }
        for r in results {
            #expect(r.hasPrefix("PT:"), "not translated: \(r)")
        }

        var drafts = FeatureDrafts()
        let draft = makeDraft(id: "d-err")
        drafts.save(draft)

        let saveFx = RecordingEffects(drafts: drafts)
        saveFx.saveError = SaveFailure()
        let saveErr = await withCoreText(hook) {
            await runDraftDeletion(DraftDeletionContext(drafts: drafts, id: draft.id), effects: saveFx)
        }
        #expect(saveErr?.hasPrefix("PT:") == true)

        let filesFx = RecordingEffects(drafts: drafts)
        filesFx.deleteFilesError = DeleteFilesFailure()
        let filesErr = await withCoreText(hook) {
            await runDraftDeletion(DraftDeletionContext(drafts: drafts, id: draft.id), effects: filesFx)
        }
        #expect(filesErr?.hasPrefix("PT:") == true)

        let keys = Set(seen.withLock { $0 })
        #expect(keys.count == 11)
        for key in keys {
            #expect(catalogKeys.contains(key), "Missing from Feature.xcstrings: \(key)")
        }
    }
}
