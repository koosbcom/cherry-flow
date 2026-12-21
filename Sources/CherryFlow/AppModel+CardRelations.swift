import CherryCore
import Foundation

// CF-504: viewing and editing a card's repositories and dependencies from TaskDetail.

extension AppModel {
    /// Current raw description of a card from memory.
    func cardDesc(for task: TaskItem) -> String {
        trelloCard(task.id)?.desc ?? details[task.id]?.desc ?? ""
    }

    /// Repositories shown on the card panel (read mode).
    func displayedCardRepos(for task: TaskItem) -> [String] {
        if let card = trelloCard(task.id) { return cardRepos(card.desc) }
        if let desc = details[task.id]?.desc { return cardRepos(desc) }
        if !task.cardRepos.isEmpty { return task.cardRepos }
        if let single = task.cardRepo ?? task.repo { return [single] }
        return []
    }

    /// Dependencies shown on the card panel (read mode).
    func displayedCardDependencies(for task: TaskItem) -> [String] {
        let raw: [String]
        if let card = trelloCard(task.id) {
            raw = dependencies(card.desc)
        } else if let desc = details[task.id]?.desc {
            raw = dependencies(desc)
        } else {
            raw = task.dependsOn
        }
        var out: [String] = []
        var seen: Set<String> = []
        for dep in raw where seen.insert(dep.lowercased()).inserted { out.append(dep) }
        return out
    }

    func cardDependencyContext(for task: TaskItem, lists: [TrelloList]? = nil) -> CardDependencyContext {
        CardDependencyContext(cardID: task.id, cardShortLink: task.shortLink, lists: lists ?? trello.value ?? [], dispatcher: files.value)
    }

    func cardDependencyTitle(for ref: String) -> String? {
        if let card = trello.value?.lazy.flatMap(\.cards).first(where: { $0.id.lowercased() == ref.lowercased() || $0.shortLink.lowercased() == ref.lowercased() }) {
            return parseTitle(card.name).title
        }
        return snapshot.tasks.first(where: { $0.id.lowercased() == ref.lowercased() || $0.shortLink.lowercased() == ref.lowercased() })?.title
    }

    func cardDependencyTaskID(for ref: String) -> String? {
        snapshot.tasks.first(where: { $0.id.lowercased() == ref.lowercased() || $0.shortLink.lowercased() == ref.lowercased() })?.id
    }

    func isKnownCardDependency(_ ref: String, for task: TaskItem) -> Bool {
        cardDependencyContext(for: task).isKnown(ref)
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
        guard onCherry else { return }
        if cardRelationsDrafts[task.id] == nil {
            cardRelationsDrafts[task.id] = CardRelationsDraft(desc: cardDesc(for: task))
        }
    }

    func cancelEditingCardRelations(for cardID: String) {
        guard cardRelationsDrafts[cardID]?.saving != true else { return }
        cardRelationsDrafts[cardID] = nil
    }

    func updateCardRelationRepoInput(_ text: String, for cardID: String) {
        guard cardRelationsDrafts[cardID] != nil else { return }
        cardRelationsDrafts[cardID]?.repoInput = text
        cardRelationsDrafts[cardID]?.repoError = nil
        cardRelationsDrafts[cardID]?.saveError = nil
    }

    func updateCardRelationDependencyInput(_ text: String, for cardID: String) {
        guard cardRelationsDrafts[cardID] != nil else { return }
        cardRelationsDrafts[cardID]?.dependencyInput = text
        cardRelationsDrafts[cardID]?.dependencyError = nil
        cardRelationsDrafts[cardID]?.saveError = nil
    }

    func addCardRelationRepo(_ repo: String, to cardID: String) {
        guard cardRelationsDrafts[cardID] != nil else { return }
        cardRelationsDrafts[cardID]?.addRepo(repo)
    }

    func addCardRelationRepoInput(to cardID: String) {
        guard cardRelationsDrafts[cardID] != nil else { return }
        cardRelationsDrafts[cardID]?.addRepoFromInput()
    }

    func removeCardRelationRepo(_ repo: String, from cardID: String) {
        guard cardRelationsDrafts[cardID] != nil else { return }
        cardRelationsDrafts[cardID]?.removeRepo(repo)
    }

    func addCardRelationDependency(_ ref: String, to task: TaskItem) {
        guard cardRelationsDrafts[task.id] != nil else { return }
        cardRelationsDrafts[task.id]?.addDependency(ref, context: cardDependencyContext(for: task))
    }

    func addCardRelationDependencyInput(to task: TaskItem) {
        guard cardRelationsDrafts[task.id] != nil else { return }
        cardRelationsDrafts[task.id]?.addDependencyFromInput(context: cardDependencyContext(for: task))
    }

    func removeCardRelationDependency(_ ref: String, from cardID: String) {
        guard cardRelationsDrafts[cardID] != nil else { return }
        cardRelationsDrafts[cardID]?.removeDependency(ref)
    }

    func liveCardRelationsValidationProblem(for task: TaskItem) -> String? {
        guard let draft = cardRelationsDrafts[task.id] else { return nil }
        return draft.liveValidationProblem(desc: cardDesc(for: task), list: task.list, context: cardDependencyContext(for: task))
    }

    func saveCardRelations(for task: TaskItem) {
        guard onCherry, var draft = cardRelationsDrafts[task.id], !draft.saving, !busyCards.contains(task.id) else { return }
        if let busy = deliveryBusy(task.id) {
            draft.recordSaveFailure(busy)
            cardRelationsDrafts[task.id] = draft
            return
        }
        let localDesc = cardDesc(for: task)
        let localPrepared = draft.prepareSave(desc: localDesc, list: task.list, context: cardDependencyContext(for: task))
        cardRelationsDrafts[task.id] = draft
        guard case .success(let localUpdated) = localPrepared else { return }

        if sample {
            applySavedCardDescription(task.id, desc: localUpdated)
            cardRelationsDrafts[task.id] = nil
            say(String(localized: "Repositories and dependencies saved", table: "CardRelations", bundle: .cherry))
            return
        }

        let cardID = task.id
        let board = store
        cardRelationsDrafts[cardID]?.saving = true
        setCardBusy(cardID, true)
        Task {
            defer {
                setCardBusy(cardID, false)
                if cardRelationsDrafts[cardID]?.saving == true {
                    cardRelationsDrafts[cardID]?.saving = false
                }
            }
            guard let reader = try? await trelloAccess().reader else {
                cardRelationsDrafts[cardID]?.recordSaveFailure(String(localized: "Could not connect to CherryAgent to save changes.", table: "CardRelations", bundle: .cherry))
                return
            }
            let fresh = await Web.load(reader.board(), store: board)
            guard fresh.status == 200, let freshLists = try? decodeLists(fresh.data) else {
                cardRelationsDrafts[cardID]?.recordSaveFailure(String(localized: "Could not read the latest card before saving. \(agentError(fresh))", table: "CardRelations", bundle: .cherry))
                return
            }
            guard board == store else {
                cardRelationsDrafts[cardID]?.recordSaveFailure(String(localized: "The board changed before saving finished. Try again.", table: "CardRelations", bundle: .cherry))
                return
            }
            guard let found = freshCard(cardID, in: freshLists) else {
                cardRelationsDrafts[cardID]?.recordSaveFailure(String(localized: "This card is no longer on the board.", table: "CardRelations", bundle: .cherry))
                return
            }
            guard var currentDraft = cardRelationsDrafts[cardID] else { return }
            let freshContext = cardDependencyContext(for: task, lists: freshLists)
            let prepared = currentDraft.prepareSave(desc: found.card.desc, list: found.list, context: freshContext)
            guard case .success(let updatedDesc) = prepared else {
                currentDraft.saving = false
                cardRelationsDrafts[cardID] = currentDraft
                return
            }
            let r = await Web.load(CherryWriter().edit(card: cardID, desc: updatedDesc), store: board)
            guard board == store else {
                cardRelationsDrafts[cardID]?.recordSaveFailure(String(localized: "The board changed before saving finished. Try again.", table: "CardRelations", bundle: .cherry))
                return
            }
            if r.status == 200 {
                applySavedCardDescription(cardID, desc: updatedDesc, lists: freshLists)
                cardRelationsDrafts[cardID] = nil
                say(String(localized: "Repositories and dependencies saved", table: "CardRelations", bundle: .cherry))
                hurryTrello()
            } else {
                cardRelationsDrafts[cardID]?.recordSaveFailure(String(localized: "Could not save changes. \(agentError(r))", table: "CardRelations", bundle: .cherry))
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
