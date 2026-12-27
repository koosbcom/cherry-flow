import CherryCore
import Foundation

// CF-504: viewing and editing a card's repositories and dependencies from TaskDetail.

extension AppModel {
    /// Origin identifying which board, store, and dispatcher folder the currently displayed card relations belong to.
    var currentCardRelationsOrigin: CardRelationsOrigin {
        CardRelationsOrigin(
            folder: folder,
            store: store,
            boardStore: sample ? store : boardStore,
            boardID: lastBoardID,
            canonicalBoardID: lastBoardCanonicalID,
            sample: sample
        )
    }

    /// True only when the board on screen is a Cherry board matching the active folder and store.
    var canEditCardRelations: Bool {
        guard onCherry, boardLists.value != nil else { return false }
        if sample { return true }
        return boardStore == store && readFolder == folder && lastBoardID != nil
    }

    func cardRelationsDraftKey(for cardID: String) -> CardRelationsDraftKey {
        CardRelationsDraftKey(origin: currentCardRelationsOrigin, cardID: cardID)
    }

    func cardRelationsDraft(for cardID: String) -> CardRelationsDraft? {
        cardRelationsDrafts[cardRelationsDraftKey(for: cardID)]
    }

    /// Card IDs and short links resolved via CherryAgent (including archived cards) for the given board origin.
    func resolvedKnownCardReferences(for origin: CardRelationsOrigin) -> Set<String> {
        guard let bucket = resolvedCardInfo[origin] else { return [] }
        return Set(bucket.values.flatMap { [$0.id, $0.shortLink].filter { !$0.isEmpty } })
    }

    private var currentServedRepos: Set<String>? {
        sample ? nil : repos
    }

    /// Drops derived card data when its board inputs change.
    func invalidateCardRelationsIndex() {
        cachedCardRelationsIndex = nil
        cachedDependencyPickerOptions = nil
        cardRelationsIndexRevision &+= 1
    }

    /// Reuse the board index across panel renders for the same board revision.
    var currentCardRelationsBoardIndex: CardRelationsBoardIndex {
        let origin = currentCardRelationsOrigin
        if let hit = cachedCardRelationsIndex, hit.revision == cardRelationsIndexRevision, hit.origin == origin {
            return hit.index
        }
        let built = CardRelationsBoardIndex(
            lists: boardLists.value ?? [],
            tasks: snapshot.tasks,
            dispatcher: files.value,
            resolvedCards: Array((resolvedCardInfo[origin] ?? [:]).values)
        )
        cachedCardRelationsIndex = (cardRelationsIndexRevision, origin, built)
        return built
    }

    /// Current raw description of a card from memory.
    func cardDesc(for task: TaskItem) -> String {
        detailDescription(task.id) ?? ""
    }

    /// Repositories shown on the card panel (read mode), parsed identically to edit mode.
    func displayedCardRepos(for task: TaskItem) -> [String] {
        if let desc = detailDescription(task.id) { return cardRepos(desc) }
        return task.cardRepos
    }

    /// Dependencies shown on the card panel (read mode), parsed identically to edit mode.
    func displayedCardDependencies(for task: TaskItem) -> [String] {
        if let desc = detailDescription(task.id) { return cardDependencies(desc) }
        var out: [String] = []
        var seen: Set<String> = []
        for dep in task.dependsOn {
            let key = cardDependencyKey(dep)
            if seen.insert(key).inserted { out.append(key) }
        }
        return out
    }

    func cardDependencyContext(
        for task: TaskItem,
        lists: [CardList]? = nil,
        origin: CardRelationsOrigin? = nil,
        extraResolved: [ResolvedCardInfo] = []
    ) -> CardDependencyContext {
        let activeOrigin = origin ?? currentCardRelationsOrigin
        if lists == nil && extraResolved.isEmpty && activeOrigin == currentCardRelationsOrigin {
            return currentCardRelationsBoardIndex.context(for: task.id, shortLink: task.shortLink)
        }
        let cached = Array((resolvedCardInfo[activeOrigin] ?? [:]).values)
        return CardDependencyContext(
            cardID: task.id,
            cardShortLink: task.shortLink,
            lists: lists ?? boardLists.value ?? [],
            dispatcher: files.value,
            resolvedCards: cached + extraResolved
        )
    }

    func cardDependencyTitle(for ref: String) -> String? {
        currentCardRelationsBoardIndex.title(for: ref)
    }

    func cardDependencyTaskID(for ref: String) -> String? {
        currentCardRelationsBoardIndex.taskID(for: ref)
    }

    func isKnownCardDependency(_ ref: String) -> Bool {
        currentCardRelationsBoardIndex.isKnown(ref)
    }

    /// Resolves any dependency references on a card missing from open lists/dispatcher (such as archived cards) via CherryAgent.
    func resolveUnknownCardDependencies(for cardID: String, desc: String, origin: CardRelationsOrigin) {
        guard !origin.sample, onCherry else { return }
        let deps = cardDependencies(desc)
        guard !deps.isEmpty else { return }
        let lists = boardLists.value ?? []
        let context: CardDependencyContext
        if origin == currentCardRelationsOrigin {
            let index = currentCardRelationsBoardIndex
            let selfShort = index.shortLinksByCardID[cardID] ?? cardID
            context = index.context(for: cardID, shortLink: selfShort)
        } else {
            let selfShort = boardCard(cardID)?.shortLink ?? cardID
            context = CardDependencyContext(
                cardID: cardID,
                cardShortLink: selfShort,
                lists: lists,
                dispatcher: files.value,
                resolvedCards: Array((resolvedCardInfo[origin] ?? [:]).values)
            )
        }
        let missing = deps.filter { !context.isKnown($0) && !context.isSelf($0) }
        guard !missing.isEmpty else { return }
        Task {
            _ = await lookupCardGraphOnAgent(missing, origin: origin, lists: lists, recordMissing: false)
        }
    }

    /// Resolves dependency references on the loaded board absent from open lists and dispatcher state so board warnings stay accurate.
    func resolveUnknownBoardDependencies(in lists: [CardList], origin: CardRelationsOrigin, atLaunch: Bool) {
        guard !origin.sample else { return }
        let dispatcher = files.value, resolved = Set((resolvedCardInfo[origin] ?? [:]).keys)
        let probed = unresolvedCardProbes[origin] ?? []
        let missing = atLaunch ? nil : Self.unknownBoardDependencies(lists, dispatcher: dispatcher, resolved: resolved, probed: probed)
        if missing?.isEmpty == true { return }
        Task {
            let refs: [String]
            if let missing { refs = missing }
            else {
                refs = await Task.detached { Self.unknownBoardDependencies(lists, dispatcher: dispatcher, resolved: resolved, probed: probed) }.value
                guard origin == currentCardRelationsOrigin, !refs.isEmpty else { return }
            }
            _ = await lookupCardGraphOnAgent(refs, origin: origin, lists: lists, recordMissing: true)
        }
    }

    nonisolated private static func unknownBoardDependencies(
        _ lists: [CardList], dispatcher: DispatcherData?, resolved: Set<String>, probed: Set<String>
    ) -> [String] {
        var known = Set(lists.flatMap { $0.cards.flatMap { [cardDependencyKey($0.id), cardDependencyKey($0.shortLink)] } })
        if let dispatcher {
            for (id, state) in dispatcher.cards {
                known.insert(cardDependencyKey(id))
                if !state.shortLink.isEmpty { known.insert(cardDependencyKey(state.shortLink)) }
            }
        }
        known.formUnion(resolved)

        var missing: [String] = []
        var seen: Set<String> = []
        for list in lists {
            for card in list.cards {
                for dep in cardDependencies(card.desc) {
                    let key = cardDependencyKey(dep)
                    if !known.contains(key), !probed.contains(key), seen.insert(key).inserted {
                        missing.append(key)
                    }
                }
            }
        }
        return missing
    }

    /// Resolves cards and their transitive dependency graph across open and archived cards via CherryAgent
    /// so archived cards and mixed open/archived cycles are both detected without stopping on open cards.
    private func lookupCardGraphOnAgent(
        _ refs: [String],
        origin: CardRelationsOrigin,
        lists: [CardList],
        recordMissing: Bool
    ) async -> [ResolvedCardInfo] {
        guard !origin.sample else { return [] }
        return await resolveTransitiveCardDependencies(
            seeds: refs,
            lists: lists,
            cached: resolvedCardInfo[origin] ?? [:]
        ) { key in
            guard origin == currentCardRelationsOrigin else { return nil }
            return await fetchCardFromAgent(key, origin: origin, recordMissing: recordMissing)
        }
    }

    private func fetchCardFromAgent(_ key: String, origin: CardRelationsOrigin, recordMissing: Bool) async -> ResolvedCardInfo? {
        let response = await Web.load(CherryWriter().card(key), store: origin.store)
        guard origin == currentCardRelationsOrigin else { return nil }
        guard response.status == 200,
              let info = try? JSONDecoder().decode(ResolvedCardInfo.self, from: response.data) else {
            if recordMissing, response.status == 404 {
                unresolvedCardProbes[origin, default: []].insert(key)
            }
            return nil
        }
        if let expectedBoard = origin.canonicalBoardID, let actualBoard = info.idBoard, actualBoard != expectedBoard {
            if recordMissing {
                unresolvedCardProbes[origin, default: []].insert(key)
            }
            return nil
        }
        cacheResolvedCard(info, for: origin)
        return info
    }

    private func cacheResolvedCard(_ info: ResolvedCardInfo, for origin: CardRelationsOrigin) {
        var bucket = resolvedCardInfo[origin] ?? [:]
        let idKey = cardDependencyKey(info.id)
        let shortKey = cardDependencyKey(info.shortLink)
        let changed = bucket[idKey] != info || (!shortKey.isEmpty && bucket[shortKey] != info)
        bucket[idKey] = info
        if !shortKey.isEmpty { bucket[shortKey] = info }
        if changed { resolvedCardInfo[origin] = bucket }
        unresolvedCardProbes[origin]?.remove(idKey)
        if !shortKey.isEmpty { unresolvedCardProbes[origin]?.remove(shortKey) }
        if changed, origin == currentCardRelationsOrigin {
            invalidateCardRelationsIndex()
            rebuild()
        }
    }

    private func cachedProjectRepos(_ project: String, index: CardRelationsBoardIndex) -> [String] {
        let served = sample ? index.taskReposSet : repos ?? []
        let cards = index.cardReposByProject[project] ?? []
        let business: String?
        if sample {
            business = nil
        } else {
            let kept = step9ByProject[project]?.business.flatMap { configBusinesses.contains($0.lowercased()) ? $0.lowercased() : nil }
            let added = step9ByProject[project]?.added?.building == true ? addedBusinessName(step9ByProject[project]?.added?.business ?? "") : nil
            business = kept ?? dispatcherBusiness(project: project, businesses: configBusinesses) ?? added
        }
        return projectRepoSources(
            project: project,
            business: business,
            served: served,
            configRepos: sample ? [:] : repoBusinesses,
            projects: step9ByProject,
            cardRepos: cards,
            configServed: sample ? [] : configServedRepos
        ).map(\.repo)
    }

    func cardRelationRepoPickerOptions(for task: TaskItem, excluding current: [String]) -> (project: [String], other: [String]) {
        _ = servedReposVersion
        let index = currentCardRelationsBoardIndex
        let own = cachedProjectRepos(task.project, index: index)
        let others = (repos ?? []).union(index.boardRepos)
        return cardRelationRepoSuggestions(projectRepos: own, otherRepos: Array(others), excluding: current)
    }

    func cardRelationDependencyPickerOptions(for task: TaskItem, excluding current: [String]) -> (project: [CardDependencyOption], other: [CardDependencyOption]) {
        let origin = currentCardRelationsOrigin
        if let hit = cachedDependencyPickerOptions,
           hit.revision == cardRelationsIndexRevision,
           hit.origin == origin,
           hit.cardID == task.id,
           hit.excluding == current {
            return hit.options
        }
        let options = cardRelationDependencySuggestions(
            project: task.project,
            tasks: snapshot.tasks,
            lists: boardLists.value ?? [],
            excluding: current,
            context: cardDependencyContext(for: task)
        )
        cachedDependencyPickerOptions = (cardRelationsIndexRevision, origin, task.id, current, options)
        return options
    }

    func beginEditingCardRelations(for task: TaskItem) {
        guard canEditCardRelations else { return }
        if !sample { readServedRepos() }
        let key = cardRelationsDraftKey(for: task.id)
        if cardRelationsDrafts[key] == nil {
            let desc = cardDesc(for: task)
            cardRelationsDrafts[key] = CardRelationsDraft(desc: desc)
            resolveUnknownCardDependencies(for: task.id, desc: desc, origin: key.origin)
        }
    }

    func cancelEditingCardRelations(for cardID: String) {
        let key = cardRelationsDraftKey(for: cardID)
        guard cardRelationsDrafts[key]?.saving != true else { return }
        cardRelationsDrafts[key] = nil
    }

    func updateCardRelationRepoInput(_ text: String, for cardID: String) {
        let key = cardRelationsDraftKey(for: cardID)
        guard cardRelationsDrafts[key] != nil else { return }
        cardRelationsDrafts[key]?.repoInput = text
        cardRelationsDrafts[key]?.repoError = nil
        cardRelationsDrafts[key]?.saveError = nil
    }

    func updateCardRelationDependencyInput(_ text: String, for cardID: String) {
        let key = cardRelationsDraftKey(for: cardID)
        guard cardRelationsDrafts[key] != nil else { return }
        cardRelationsDrafts[key]?.dependencyInput = text
        cardRelationsDrafts[key]?.dependencyError = nil
        cardRelationsDrafts[key]?.saveError = nil
    }

    func addCardRelationRepo(_ repo: String, to cardID: String) {
        let key = cardRelationsDraftKey(for: cardID)
        guard cardRelationsDrafts[key] != nil else { return }
        cardRelationsDrafts[key]?.addRepo(repo)
    }

    func addCardRelationRepoInput(to cardID: String) {
        let key = cardRelationsDraftKey(for: cardID)
        guard cardRelationsDrafts[key] != nil else { return }
        cardRelationsDrafts[key]?.addRepoFromInput()
    }

    func removeCardRelationRepo(_ repo: String, from cardID: String) {
        let key = cardRelationsDraftKey(for: cardID)
        guard cardRelationsDrafts[key] != nil else { return }
        cardRelationsDrafts[key]?.removeRepo(repo)
    }

    func addCardRelationDependency(_ ref: String, to task: TaskItem) {
        let key = cardRelationsDraftKey(for: task.id)
        guard cardRelationsDrafts[key] != nil else { return }
        cardRelationsDrafts[key]?.addDependency(ref, context: cardDependencyContext(for: task, origin: key.origin))
    }

    func addCardRelationDependencyInput(to task: TaskItem) {
        let origin = currentCardRelationsOrigin
        let key = CardRelationsDraftKey(origin: origin, cardID: task.id)
        guard let draft = cardRelationsDrafts[key], !draft.saving else { return }
        let context = cardDependencyContext(for: task, origin: origin)
        let raw = draft.dependencyInput
        if cardRelationsDrafts[key]?.addDependencyFromInput(context: context) == true { return }
        guard !sample else { return }
        // If the only error is that the card is absent from open lists/dispatcher (e.g. archived), ask CherryAgent.
        guard cardDependencyProblem(raw, existing: draft.dependencies, context: context, allowUnknown: true) == nil else { return }
        let candidate = normalizeCardDependency(raw, context: context)
        let lists = boardLists.value ?? []
        Task {
            let resolved = await lookupCardGraphOnAgent([candidate], origin: origin, lists: lists, recordMissing: false)
            guard !resolved.isEmpty else { return }
            guard origin == currentCardRelationsOrigin,
                  var latest = cardRelationsDrafts[key],
                  !latest.saving,
                  normalizeCardDependency(latest.dependencyInput, context: context) == candidate else { return }
            let updatedContext = cardDependencyContext(for: task, origin: origin, extraResolved: resolved)
            _ = latest.addDependencyFromInput(context: updatedContext)
            cardRelationsDrafts[key] = latest
        }
    }

    func removeCardRelationDependency(_ ref: String, from cardID: String) {
        let key = cardRelationsDraftKey(for: cardID)
        guard cardRelationsDrafts[key] != nil else { return }
        cardRelationsDrafts[key]?.removeDependency(ref)
    }

    func liveCardRelationsValidationProblem(for task: TaskItem) -> String? {
        _ = servedReposVersion
        let origin = currentCardRelationsOrigin
        let key = CardRelationsDraftKey(origin: origin, cardID: task.id)
        guard let draft = cardRelationsDrafts[key] else { return nil }
        return draft.liveValidationProblem(
            desc: cardDesc(for: task),
            list: task.list,
            context: cardDependencyContext(for: task, origin: origin),
            servedRepos: currentServedRepos
        )
    }

    func saveCardRelations(for task: TaskItem) {
        let origin = currentCardRelationsOrigin
        let draftKey = CardRelationsDraftKey(origin: origin, cardID: task.id)
        guard canEditCardRelations, var draft = cardRelationsDrafts[draftKey], !draft.saving, !busyCards.contains(task.id) else { return }
        if let busy = deliveryBusy(task.id) {
            draft.recordSaveFailure(busy)
            cardRelationsDrafts[draftKey] = draft
            return
        }

        if sample {
            let localDesc = cardDesc(for: task)
            let localContext = cardDependencyContext(for: task, origin: origin)
            let localPrepared = draft.prepareSave(
                desc: localDesc,
                list: task.list,
                context: localContext,
                servedRepos: nil
            )
            cardRelationsDrafts[draftKey] = draft
            guard case .success(let localUpdated) = localPrepared else { return }
            applySavedCardDescription(task.id, desc: localUpdated, origin: origin)
            cardRelationsDrafts[draftKey] = nil
            say(String(localized: "Repositories and dependencies saved", table: "CardRelations", bundle: .cherry))
            return
        }

        // On a live Cherry board, always fetch the latest card and 3-way reconcile before validating
        // list/repository requirements so independent concurrent additions are never falsely blocked.
        let cardID = task.id
        cardRelationsDrafts[draftKey]?.saving = true
        setCardBusy(cardID, true)
        Task {
            defer {
                setCardBusy(cardID, false)
                if cardRelationsDrafts[draftKey]?.saving == true {
                    cardRelationsDrafts[draftKey]?.saving = false
                }
            }
            guard let reader = try? await boardAccess().reader else {
                cardRelationsDrafts[draftKey]?.recordSaveFailure(String(localized: "Could not connect to CherryAgent to save changes.", table: "CardRelations", bundle: .cherry))
                return
            }
            guard origin == currentCardRelationsOrigin, origin.boardID == nil || reader.boardID == origin.boardID else {
                cardRelationsDrafts[draftKey]?.recordSaveFailure(String(localized: "The board changed before saving finished. Try again.", table: "CardRelations", bundle: .cherry))
                return
            }
            let fresh = await Web.load(reader.board(), store: origin.store)
            guard fresh.status == 200, let freshLists = try? decodeLists(fresh.data) else {
                cardRelationsDrafts[draftKey]?.recordSaveFailure(String(localized: "Could not read the latest card before saving. \(agentError(fresh))", table: "CardRelations", bundle: .cherry))
                return
            }
            let freshCanonical = boardIdOfLists(fresh.data)
            guard origin == currentCardRelationsOrigin,
                  origin.canonicalBoardID == nil || freshCanonical == nil || freshCanonical == origin.canonicalBoardID else {
                cardRelationsDrafts[draftKey]?.recordSaveFailure(String(localized: "The board changed before saving finished. Try again.", table: "CardRelations", bundle: .cherry))
                return
            }
            guard let found = freshCard(cardID, in: freshLists) else {
                cardRelationsDrafts[draftKey]?.recordSaveFailure(String(localized: "This card is no longer on the board.", table: "CardRelations", bundle: .cherry))
                return
            }
            let freshListID = listIDs(fresh.data)[found.list]
            guard var currentDraft = cardRelationsDrafts[draftKey] else { return }

            let preliminaryContext = cardDependencyContext(for: task, lists: freshLists, origin: origin)
            let lookupTargets = cardDependencyTraversalSeeds(
                draft: currentDraft,
                freshDesc: found.card.desc,
                context: preliminaryContext
            )
            let extraResolved = await lookupCardGraphOnAgent(lookupTargets, origin: origin, lists: freshLists, recordMissing: false)
            guard origin == currentCardRelationsOrigin else {
                cardRelationsDrafts[draftKey]?.recordSaveFailure(String(localized: "The board changed before saving finished. Try again.", table: "CardRelations", bundle: .cherry))
                return
            }

            readServedRepos()
            let freshContext = cardDependencyContext(for: task, lists: freshLists, origin: origin, extraResolved: extraResolved)
            let prepared = currentDraft.prepareSave(
                desc: found.card.desc,
                list: found.list,
                context: freshContext,
                servedRepos: currentServedRepos,
                reconcile: true
            )
            guard case .success(let updatedDesc) = prepared else {
                currentDraft.saving = false
                cardRelationsDrafts[draftKey] = currentDraft
                return
            }

            let r = await Web.load(
                CherryWriter().edit(card: cardID, desc: updatedDesc, ifList: freshListID, ifDesc: found.card.desc),
                store: origin.store
            )
            guard origin == currentCardRelationsOrigin else {
                cardRelationsDrafts[draftKey]?.recordSaveFailure(String(localized: "The board changed before saving finished. Try again.", table: "CardRelations", bundle: .cherry))
                return
            }
            if r.status == 200 {
                applySavedCardDescription(cardID, desc: updatedDesc, origin: origin)
                cardRelationsDrafts[draftKey] = nil
                say(String(localized: "Repositories and dependencies saved", table: "CardRelations", bundle: .cherry))
                hurryBoard()
            } else if r.status == 409 {
                cardRelationsDrafts[draftKey]?.recordSaveFailure(String(localized: "This card changed while saving. Review your changes and try again.", table: "CardRelations", bundle: .cherry))
                hurryBoard()
            } else {
                cardRelationsDrafts[draftKey]?.recordSaveFailure(String(localized: "Could not save changes. \(agentError(r))", table: "CardRelations", bundle: .cherry))
            }
        }
    }

    private func freshCard(_ cardID: String, in lists: [CardList]) -> (card: BoardCard, list: ListKind)? {
        for list in lists {
            guard let kind = ListKind(listName: list.name),
                  let card = list.cards.first(where: { $0.id == cardID }) else { continue }
            return (card, kind)
        }
        return nil
    }
}
