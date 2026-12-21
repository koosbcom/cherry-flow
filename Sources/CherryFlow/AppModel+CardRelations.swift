import CherryCore
import Foundation

// CF-504: viewing and editing a card's repositories and dependencies from TaskDetail.

extension AppModel {
    /// Origin identifying which board, store, and dispatcher folder the currently displayed card relations belong to.
    var currentCardRelationsOrigin: CardRelationsOrigin {
        CardRelationsOrigin(
            folder: folder,
            store: store,
            trelloStore: sample ? store : trelloStore,
            boardID: trelloBoard,
            canonicalBoardID: trelloBoardCanonical,
            sample: sample
        )
    }

    /// True only when the board on screen is a Cherry board matching the active folder and store.
    var canEditCardRelations: Bool {
        guard onCherry, trello.value != nil else { return false }
        if sample { return true }
        return trelloStore == store && readFolder == folder && trelloBoard != nil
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

    /// Current raw description of a card from memory.
    func cardDesc(for task: TaskItem) -> String {
        trelloCard(task.id)?.desc ?? details[task.id]?.desc ?? ""
    }

    /// Repositories shown on the card panel (read mode), parsed identically to edit mode.
    func displayedCardRepos(for task: TaskItem) -> [String] {
        if let card = trelloCard(task.id) { return cardRepos(card.desc) }
        if let desc = details[task.id]?.desc { return cardRepos(desc) }
        return task.cardRepos
    }

    /// Dependencies shown on the card panel (read mode), parsed identically to edit mode.
    func displayedCardDependencies(for task: TaskItem) -> [String] {
        if let card = trelloCard(task.id) { return cardDependencies(card.desc) }
        if let desc = details[task.id]?.desc { return cardDependencies(desc) }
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
        lists: [TrelloList]? = nil,
        origin: CardRelationsOrigin? = nil,
        extraResolved: [ResolvedCardInfo] = []
    ) -> CardDependencyContext {
        let activeOrigin = origin ?? currentCardRelationsOrigin
        let cached = Array((resolvedCardInfo[activeOrigin] ?? [:]).values)
        return CardDependencyContext(
            cardID: task.id,
            cardShortLink: task.shortLink,
            lists: lists ?? trello.value ?? [],
            dispatcher: files.value,
            resolvedCards: cached + extraResolved
        )
    }

    func cardDependencyTitle(for ref: String, task: TaskItem) -> String? {
        let context = cardDependencyContext(for: task)
        let targetKey = cardDependencyKey(context.resolve(ref) ?? ref)
        if let card = trello.value?.lazy.flatMap(\.cards).first(where: {
            cardDependencyKey($0.id) == targetKey || cardDependencyKey($0.shortLink) == targetKey
        }) {
            return parseTitle(card.name).title
        }
        if let match = snapshot.tasks.first(where: {
            cardDependencyKey($0.id) == targetKey || cardDependencyKey($0.shortLink) == targetKey
        }) {
            return match.title
        }
        if let resolved = resolvedCardInfo[currentCardRelationsOrigin]?.values.first(where: {
            cardDependencyKey($0.id) == targetKey || cardDependencyKey($0.shortLink) == targetKey
        }) {
            return resolved.title
        }
        return nil
    }

    func cardDependencyTaskID(for ref: String, task: TaskItem) -> String? {
        let context = cardDependencyContext(for: task)
        guard let resolved = context.resolve(ref) else { return nil }
        let targetKey = cardDependencyKey(resolved)
        return snapshot.tasks.first(where: {
            cardDependencyKey($0.id) == targetKey || cardDependencyKey($0.shortLink) == targetKey
        })?.id
    }

    func isKnownCardDependency(_ ref: String, for task: TaskItem) -> Bool {
        cardDependencyContext(for: task).isKnown(ref)
    }

    /// Resolves any dependency references on a card missing from open lists/dispatcher (such as archived cards) via CherryAgent.
    func resolveUnknownCardDependencies(for cardID: String, desc: String, origin: CardRelationsOrigin) {
        guard !origin.sample, onCherry else { return }
        let deps = cardDependencies(desc)
        guard !deps.isEmpty else { return }
        let lists = trello.value ?? []
        let selfShort = trelloCard(cardID)?.shortLink ?? cardID
        let context = CardDependencyContext(
            cardID: cardID,
            cardShortLink: selfShort,
            lists: lists,
            dispatcher: files.value,
            resolvedCards: Array((resolvedCardInfo[origin] ?? [:]).values)
        )
        let missing = deps.filter { !context.isKnown($0) && !context.isSelf($0) }
        guard !missing.isEmpty else { return }
        Task {
            _ = await lookupCardGraphOnAgent(missing, origin: origin, lists: lists, recordMissing: false)
        }
    }

    /// Resolves dependency references on the loaded board absent from open lists and dispatcher state so board warnings stay accurate.
    func resolveUnknownBoardDependencies(in lists: [TrelloList], origin: CardRelationsOrigin) {
        guard !origin.sample else { return }
        var known = Set(lists.flatMap { $0.cards.flatMap { [cardDependencyKey($0.id), cardDependencyKey($0.shortLink)] } })
        if let dispatcher = files.value {
            for (id, state) in dispatcher.cards {
                known.insert(cardDependencyKey(id))
                if !state.shortLink.isEmpty { known.insert(cardDependencyKey(state.shortLink)) }
            }
        }
        for key in (resolvedCardInfo[origin] ?? [:]).keys { known.insert(key) }
        let probed = unresolvedCardProbes[origin] ?? []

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
        guard !missing.isEmpty else { return }
        Task {
            _ = await lookupCardGraphOnAgent(missing, origin: origin, lists: lists, recordMissing: true)
        }
    }

    /// Resolves cards and their transitive non-open dependency graph via CherryAgent so archived cards and archived cycles are both detected.
    private func lookupCardGraphOnAgent(
        _ refs: [String],
        origin: CardRelationsOrigin,
        lists: [TrelloList],
        recordMissing: Bool
    ) async -> [ResolvedCardInfo] {
        guard !origin.sample else { return [] }
        let openKeys = Set(lists.flatMap { $0.cards.flatMap { [cardDependencyKey($0.id), cardDependencyKey($0.shortLink)] } })
        var queue = refs.map(cardDependencyKey)
        var visited: Set<String> = []
        var collected: [ResolvedCardInfo] = []
        var index = 0

        while index < queue.count, visited.count < 64 {
            let key = queue[index]
            index += 1
            guard !key.isEmpty, visited.insert(key).inserted, !openKeys.contains(key) else { continue }
            guard origin == currentCardRelationsOrigin else { break }

            let resolved: ResolvedCardInfo?
            if let cached = resolvedCardInfo[origin]?[key], cached.desc != nil {
                resolved = cached
            } else {
                resolved = await fetchCardFromAgent(key, origin: origin, recordMissing: recordMissing)
            }
            guard let info = resolved else { continue }
            collected.append(info)
            for dep in info.dependencies {
                let depKey = cardDependencyKey(dep)
                if !openKeys.contains(depKey), !visited.contains(depKey) {
                    queue.append(depKey)
                }
            }
        }
        return collected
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
        resolvedCardInfo[origin] = bucket
        unresolvedCardProbes[origin]?.remove(idKey)
        if !shortKey.isEmpty { unresolvedCardProbes[origin]?.remove(shortKey) }
        if changed, origin == currentCardRelationsOrigin {
            rebuild()
        }
    }

    func cardRelationRepoPickerOptions(for task: TaskItem, excluding current: [String]) -> (project: [String], other: [String]) {
        let own = featureRepos(task.project)
        let others = Set(taskRepos).union(snapshot.tasks.flatMap { $0.cardRepos + [$0.repo, $0.cardRepo].compactMap { $0 } })
        return cardRelationRepoSuggestions(projectRepos: own, otherRepos: Array(others), excluding: current)
    }

    func cardRelationDependencyPickerOptions(for task: TaskItem, excluding current: [String]) -> (project: [CardDependencyOption], other: [CardDependencyOption]) {
        let context = cardDependencyContext(for: task)
        return cardRelationDependencySuggestions(
            project: task.project,
            tasks: snapshot.tasks,
            lists: trello.value ?? [],
            excluding: current,
            context: context
        )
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
        let lists = trello.value ?? []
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
            guard let reader = try? await trelloAccess().reader else {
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
            let lookupTargets = currentDraft.unresolvedDependenciesNeedingLookup(context: preliminaryContext)
                + cardDependencies(found.card.desc).filter { !preliminaryContext.isKnown($0) && !preliminaryContext.isSelf($0) }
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
                hurryTrello()
            } else if r.status == 409 {
                cardRelationsDrafts[draftKey]?.recordSaveFailure(String(localized: "This card changed while saving. Review your changes and try again.", table: "CardRelations", bundle: .cherry))
                hurryTrello()
            } else {
                cardRelationsDrafts[draftKey]?.recordSaveFailure(String(localized: "Could not save changes. \(agentError(r))", table: "CardRelations", bundle: .cherry))
            }
        }
    }

    private func freshCard(_ cardID: String, in lists: [TrelloList]) -> (card: TrelloCard, list: ListKind)? {
        for list in lists {
            guard let kind = ListKind(listName: list.name),
                  let card = list.cards.first(where: { $0.id == cardID }) else { continue }
            return (card, kind)
        }
        return nil
    }
}
