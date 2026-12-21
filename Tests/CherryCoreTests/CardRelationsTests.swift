import Foundation
import Testing
@testable import CherryCore

@Suite struct CardRelationsTests {
    private func sampleLists() -> [TrelloList] {
        [
            TrelloList(name: "Backlog", cards: [
                TrelloCard(
                    id: "CF-10", shortLink: "CF-10",
                    name: "[Storefront] Checkout polish",
                    desc: "Topic: Checkout\nRepo: acme/web\nDepends on: none\n\n## Goal\nPolish checkout.",
                    lastActivity: noon
                ),
                TrelloCard(
                    id: "CF-11", shortLink: "CF-11",
                    name: "[Storefront] Payment retries",
                    desc: "Repo: acme/api\nDepends on: D1 CF-10\n\n## Goal\nRetry payments.",
                    lastActivity: noon
                ),
                TrelloCard(
                    id: "CF-12", shortLink: "CF-12",
                    name: "[Storefront] Receipt email",
                    desc: "Repo: acme/mailer\nDepends on: D1 CF-11\n\n## Goal\nSend receipts.",
                    lastActivity: noon
                ),
                TrelloCard(
                    id: "CF-13", shortLink: "CF-13",
                    name: "[Storefront] Standalone task",
                    desc: "Repo: acme/web\nDepends on: none\n\n## Goal\nStandalone.",
                    lastActivity: noon
                ),
            ]),
            TrelloList(name: "To Do", cards: [
                TrelloCard(
                    id: "CF-20", shortLink: "CF-20",
                    name: "[Storefront] Active card",
                    desc: "Type: build\nRepo: acme/web · Path: Sources/Web · Spec: none\nDepends on: D1 CF-13\n\n## Acceptance criteria\n- tests pass",
                    lastActivity: noon
                ),
            ]),
            TrelloList(name: "Done", cards: [
                TrelloCard(
                    id: "CF-5", shortLink: "CF-5",
                    name: "[Billing] Tax engine",
                    desc: "Repo: acme/billing\nDepends on: none\n\n## Acceptance criteria\n- done",
                    lastActivity: ago(2)
                ),
            ]),
            TrelloList(name: "Discarded", cards: [
                TrelloCard(
                    id: "CF-99", shortLink: "CF-99",
                    name: "[Storefront] Dropped idea",
                    desc: "Repo: acme/web\nDepends on: none",
                    lastActivity: ago(5)
                ),
            ]),
        ]
    }

    // MARK: - Parsing repositories

    @Test("AC1 parses single Repo:, multi-repo Repos:, comma-separated Repo:, multiple Repo: lines, and ignores code blocks & project rules")
    func parsingRepos() {
        #expect(cardRepos("Repo: acme/web · Path: Sources · Spec: none\nDepends on: none") == ["acme/web"])
        #expect(cardRepos("Repo: acme/web\nRepos: acme/web, acme/api, acme/worker\nDepends on: none") == ["acme/web", "acme/api", "acme/worker"])
        #expect(cardRepos("Repo: acme/web, acme/api · Path: src\nDepends on: none") == ["acme/web", "acme/api"])
        #expect(cardRepos("Repo: acme/web\nRepo: ACME/web\nRepo: acme/api") == ["acme/web", "acme/api"])
        #expect(cardRepos("No repo line here") == [])

        let withCodeAndRules = """
        Repo: acme/web
        Depends on: none

        ## Context
        ```
        Repo: fake/from-code
        Repos: fake/one, fake/two
        ```
        \(projectRulesHeading)<project-rules project="Storefront">
        Repo: fake/from-rules
        </project-rules>
        """
        #expect(cardRepos(withCodeAndRules) == ["acme/web"])
    }

    // MARK: - Rewriting descriptions

    @Test("AC2 adding and removing repositories rewrites Repo:/Repos: cleanly while preserving Path:, body, and project rules")
    func rewriteRepos() {
        let rules = projectRulesHeading + "<project-rules project=\"Storefront\">\n- Run lint\n</project-rules>"
        let original = "Type: build\nRepo: acme/web · Path: Sources · Spec: none\nDepends on: D1 CF-13\n\n## Acceptance criteria\n- pass" + rules

        let added = updatingCardRelations(
            in: original,
            repos: ["acme/web", "acme/api"],
            dependencies: ["CF-13"],
            reposChanged: true,
            dependenciesChanged: false
        )
        #expect(added.contains("Repo: acme/web · Path: Sources · Spec: none\nRepos: acme/web, acme/api\nDepends on: D1 CF-13"))
        #expect(added.hasSuffix(rules))
        #expect(cardRepos(added) == ["acme/web", "acme/api"])
        #expect(repoLine(added) == "acme/web")
        #expect(toDoProblems(title: "[Storefront] Card", desc: added, cardExists: { $0 == "CF-13" }) == nil)

        // Removing the first repo promotes the remaining one and collapses Repos: on non-stage cards.
        let removedFirst = updatingCardRelations(
            in: added,
            repos: ["acme/api"],
            dependencies: ["CF-13"],
            reposChanged: true,
            dependenciesChanged: false
        )
        #expect(removedFirst.contains("Repo: acme/api · Path: Sources · Spec: none\nDepends on: D1 CF-13"))
        #expect(!removedFirst.contains("Repos:"))
        #expect(cardRepos(removedFirst) == ["acme/api"])
        #expect(repoLine(removedFirst) == "acme/api")

        // Removing all repos on a Backlog card removes Repo: while keeping Path:/Spec: metadata.
        let removedAll = updatingCardRelations(
            in: removedFirst,
            repos: [],
            dependencies: ["CF-13"],
            reposChanged: true,
            dependenciesChanged: false
        )
        #expect(cardRepos(removedAll) == [])
        #expect(removedAll.contains("Path: Sources · Spec: none"))
        #expect(removedAll.hasSuffix(rules))
    }

    @Test("AC2 stage cards keep their Repos: line even when narrowed to one repository")
    func rewriteStageCardRepos() {
        let stageDesc = "Topic: Checkout\nStage: dev\nRepo: acme/web\nRepos: acme/web, acme/api\nDepends on: none\n\n## Goal\nVerify dev."
        let updated = updatingCardRelations(
            in: stageDesc,
            repos: ["acme/api"],
            dependencies: [],
            reposChanged: true,
            dependenciesChanged: false
        )
        #expect(updated.contains("Stage: dev\nRepo: acme/api\nRepos: acme/api\nDepends on: none"))
        #expect(cardRepos(updated) == ["acme/api"])
    }

    @Test("AC2 adding and removing dependencies writes canonical Depends on: lines and leaves code blocks untouched")
    func rewriteDependencies() {
        let original = """
        Repo: acme/web
        Depends on: D1 CF-10 merged

        ## Context
        ```
        Depends on: D1 CF-999
        ```
        """
        let added = updatingCardRelations(
            in: original,
            repos: ["acme/web"],
            dependencies: ["CF-10", "CF-13"],
            reposChanged: false,
            dependenciesChanged: true
        )
        #expect(added.contains("Repo: acme/web\nDepends on: D1 CF-10, D2 CF-13"))
        #expect(added.contains("Depends on: D1 CF-999"))
        #expect(dependencies(added) == ["CF-10", "CF-13"])

        let cleared = updatingCardRelations(
            in: added,
            repos: ["acme/web"],
            dependencies: [],
            reposChanged: false,
            dependenciesChanged: true
        )
        #expect(cleared.contains("Repo: acme/web\nDepends on: none"))
        #expect(dependencies(cleared) == [])
    }

    @Test("AC2 inserts Repo: and Depends on: into a card that had neither")
    func insertIntoPlainCard() {
        let plain = "## Goal\nPlain backlog note."
        let updated = updatingCardRelations(
            in: plain,
            repos: ["acme/web"],
            dependencies: ["CF-10"],
            reposChanged: true,
            dependenciesChanged: true
        )
        #expect(updated == "Repo: acme/web\nDepends on: D1 CF-10\n\n## Goal\nPlain backlog note.")
        #expect(cardRepos(updated) == ["acme/web"])
        #expect(dependencies(updated) == ["CF-10"])
    }

    // MARK: - Validation & Draft preservation

    @Test("AC4 validation rejects bad repos, duplicates, unknown cards, self-dependencies and cycles without losing pending edits")
    func validationPreservesPendingChanges() {
        let lists = sampleLists()
        let context = CardDependencyContext(cardID: "CF-10", cardShortLink: "CF-10", lists: lists)
        var draft = CardRelationsDraft(desc: lists[0].cards[0].desc)
        #expect(draft.repos == ["acme/web"])
        #expect(draft.dependencies == [])

        // Add one valid repo and one valid dependency first.
        let ok1 = draft.addRepo("acme/api")
        #expect(ok1)
        let ok2 = draft.addDependency("cf-13", context: context)
        #expect(ok2)
        #expect(draft.repos == ["acme/web", "acme/api"])
        #expect(draft.dependencies == ["CF-13"])

        // Invalid repo format keeps repoInput and pending edits intact.
        draft.repoInput = "not-a-repo"
        let ok3 = draft.addRepoFromInput()
        #expect(!ok3)
        #expect(draft.repoError != nil)
        #expect(draft.repoInput == "not-a-repo")
        #expect(draft.repos == ["acme/web", "acme/api"])
        #expect(draft.dependencies == ["CF-13"])

        // Placeholder owner/repo and duplicate repos are rejected.
        draft.repoInput = "owner/repo"
        let ok4 = draft.addRepoFromInput()
        #expect(!ok4)
        #expect(draft.repoError != nil)
        draft.repoInput = "ACME/WEB"
        let ok5 = draft.addRepoFromInput()
        #expect(!ok5)
        #expect(draft.repoError == "ACME/WEB is already listed on this card.")
        draft.repoInput = ""

        // Self-dependency, unknown card, duplicate, and transitive cycle (CF-12 -> CF-11 -> CF-10) are rejected.
        draft.dependencyInput = "CF-10"
        let ok6 = draft.addDependencyFromInput(context: context)
        #expect(!ok6)
        #expect(draft.dependencyError == "A card cannot depend on itself.")
        #expect(draft.dependencyInput == "CF-10")

        draft.dependencyInput = "CF-999"
        let ok7 = draft.addDependencyFromInput(context: context)
        #expect(!ok7)
        #expect(draft.dependencyError == "Card CF-999 was not found on the board.")

        draft.dependencyInput = "CF-13"
        let ok8 = draft.addDependencyFromInput(context: context)
        #expect(!ok8)
        #expect(draft.dependencyError == "CF-13 is already listed as a dependency.")

        draft.dependencyInput = "CF-12"
        let ok9 = draft.addDependencyFromInput(context: context)
        #expect(!ok9)
        #expect(draft.dependencyError == "Adding CF-12 would create a dependency cycle.")
        #expect(draft.dependencyInput == "CF-12")

        // Every pending change made earlier is still intact.
        #expect(draft.repos == ["acme/web", "acme/api"])
        #expect(draft.dependencies == ["CF-13"])
    }

    @Test("AC4 removing all repos is blocked in To Do/Ready/active lists and allowed in Backlog, without losing pending state")
    func emptyReposValidationByList() {
        let lists = sampleLists()
        let context = CardDependencyContext(cardID: "CF-20", cardShortLink: "CF-20", lists: lists)
        let desc = lists[1].cards[0].desc

        var todoDraft = CardRelationsDraft(desc: desc)
        todoDraft.removeRepo("acme/web")
        todoDraft.removeDependency("CF-13")
        #expect(todoDraft.repos.isEmpty)

        let todoResult = todoDraft.prepareSave(desc: desc, list: .toDo, context: context)
        if case .failure(.validation(let msg)) = todoResult {
            #expect(msg.contains("at least one repository"))
        } else {
            Issue.record("Expected validation error for empty repos in To Do")
        }
        // Pending edits stay intact after the validation error.
        #expect(todoDraft.repos.isEmpty)
        #expect(todoDraft.dependencies.isEmpty)
        #expect(todoDraft.validationError != nil)

        // Backlog allows removing the last repository.
        var backlogDraft = CardRelationsDraft(desc: lists[0].cards[0].desc)
        backlogDraft.removeRepo("acme/web")
        let backlogContext = CardDependencyContext(cardID: "CF-10", cardShortLink: "CF-10", lists: lists)
        let backlogResult = backlogDraft.prepareSave(desc: lists[0].cards[0].desc, list: .backlog, context: backlogContext)
        if case .success(let updated) = backlogResult {
            #expect(cardRepos(updated).isEmpty)
        } else {
            Issue.record("Expected Backlog card to allow removing all repositories")
        }
    }

    @Test("AC4 save failure preserves all pending edits and typed inputs for retry")
    func saveFailurePreservesPendingEdits() {
        let lists = sampleLists()
        let context = CardDependencyContext(cardID: "CF-20", cardShortLink: "CF-20", lists: lists)
        let desc = lists[1].cards[0].desc

        var draft = CardRelationsDraft(desc: desc)
        let ok10 = draft.addRepo("acme/api")
        #expect(ok10)
        draft.removeDependency("CF-13")
        let ok11 = draft.addDependency("CF-5", context: context)
        #expect(ok11)

        let prepared = draft.prepareSave(desc: desc, list: .toDo, context: context)
        guard case .success = prepared else {
            Issue.record("Expected prepareSave to succeed")
            return
        }
        draft.saving = true
        draft.recordSaveFailure("Could not save changes. CherryAgent is not answering.")

        #expect(!draft.saving)
        #expect(draft.saveError == "Could not save changes. CherryAgent is not answering.")
        #expect(draft.repos == ["acme/web", "acme/api"])
        #expect(draft.dependencies == ["CF-5"])
        #expect(draft.hasChanges)
        #expect(draft.canAttemptSave)
    }

    @Test("AC4 prepareSave commits valid typed input and rejects invalid typed input without clearing it")
    func prepareSaveCommitsPendingInputs() {
        let lists = sampleLists()
        let context = CardDependencyContext(cardID: "CF-20", cardShortLink: "CF-20", lists: lists)
        let desc = lists[1].cards[0].desc

        var badDraft = CardRelationsDraft(desc: desc)
        badDraft.repoInput = "bad"
        let badResult = badDraft.prepareSave(desc: desc, list: .toDo, context: context)
        if case .failure(.validation) = badResult {
            #expect(badDraft.repoInput == "bad")
            #expect(badDraft.repoError != nil)
        } else {
            Issue.record("Expected invalid typed repo input to block save")
        }

        var goodDraft = CardRelationsDraft(desc: desc)
        goodDraft.repoInput = "acme/api"
        goodDraft.dependencyInput = "D1 CF-5 merged"
        let goodResult = goodDraft.prepareSave(desc: desc, list: .toDo, context: context)
        if case .success(let updated) = goodResult {
            #expect(goodDraft.repoInput.isEmpty)
            #expect(goodDraft.dependencyInput.isEmpty)
            #expect(cardRepos(updated) == ["acme/web", "acme/api"])
            #expect(dependencies(updated) == ["CF-13", "CF-5"])
        } else {
            Issue.record("Expected valid typed inputs to commit on save")
        }
    }

    @Test("AC4 description length limit is enforced on To Do and Ready cards without counting project rules")
    func lengthLimitEnforced() {
        let lists = sampleLists()
        let context = CardDependencyContext(cardID: "CF-20", cardShortLink: "CF-20", lists: lists)
        let base = "Repo: acme/web\nDepends on: none\n\n## Acceptance criteria\n"
        let longBody = base + String(repeating: "a", count: 7_995 - base.utf16.count)
        var draft = CardRelationsDraft(desc: longBody)
        let ok12 = draft.addRepo("acme/a-very-long-repository-name")
        #expect(ok12)
        let result = draft.prepareSave(desc: longBody, list: .toDo, context: context)
        if case .failure(.validation(let msg)) = result {
            #expect(msg.contains("8,000"))
        } else {
            Issue.record("Expected 8,000 character limit error in To Do")
        }
        #expect(draft.repos == ["acme/web", "acme/a-very-long-repository-name"])
    }

    // MARK: - Suggestions & Snapshot integration

    @Test("Suggestions put project items first and exclude self, already-selected, discarded, and cyclic cards")
    func suggestionsFiltering() {
        let lists = sampleLists()
        let snap = buildSnapshot(trello: lists, dispatcher: DispatcherData(), t3: nil, now: noon)
        let context = CardDependencyContext(cardID: "CF-10", cardShortLink: "CF-10", lists: lists)

        let repos = cardRelationRepoSuggestions(
            projectRepos: ["acme/web", "acme/api"],
            otherRepos: ["acme/billing", "acme/api"],
            excluding: ["ACME/WEB"]
        )
        #expect(repos.project == ["acme/api"])
        #expect(repos.other == ["acme/billing"])

        let deps = cardRelationDependencySuggestions(
            project: "Storefront",
            tasks: snap.tasks,
            excluding: ["CF-13"],
            context: context
        )
        // CF-10 (self), CF-11 & CF-12 (would cycle back to CF-10), CF-13 (already selected), CF-99 (discarded) excluded.
        #expect(deps.project.map(\.id) == ["CF-20"])
        #expect(deps.other.map(\.id) == ["CF-5"])
    }

    @Test("BoardSnapshot exposes TaskItem.cardRepos and updates dependencies and stuck state after edits")
    func snapshotReflectsUpdatedRelations() {
        let broken = [
            TrelloList(name: "To Do", cards: [
                TrelloCard(
                    id: "CF-1", shortLink: "CF-1",
                    name: "[Storefront] First",
                    desc: "Repo: acme/web\nDepends on: none",
                    lastActivity: noon
                ),
                TrelloCard(
                    id: "CF-2", shortLink: "CF-2",
                    name: "[Storefront] Second",
                    desc: "Repo: acme/web\nDepends on: D1 CF-999",
                    lastActivity: noon
                ),
            ]),
        ]
        let before = buildSnapshot(trello: broken, dispatcher: DispatcherData(), t3: nil, now: noon)
        #expect(before.tasks.first { $0.id == "CF-2" }?.stuck != nil)

        let updatedDesc = updatingCardRelations(
            in: broken[0].cards[1].desc,
            repos: ["acme/web", "acme/api"],
            dependencies: ["CF-1"]
        )
        let fixed = editingCards(broken) { c in if c.id == "CF-2" { c.desc = updatedDesc } }
        let after = buildSnapshot(trello: fixed, dispatcher: DispatcherData(), t3: nil, now: noon)
        let task = after.tasks.first { $0.id == "CF-2" }
        #expect(task?.cardRepo == "acme/web")
        #expect(task?.cardRepos == ["acme/web", "acme/api"])
        #expect(task?.dependsOn == ["CF-1"])
        #expect(task?.stuck == nil)
    }

    // MARK: - Localization checks

    @Test("CF-504 new source files have no unlocalized SwiftUI literals or untranslated English sentences")
    func localizationChecks() throws {
        let files = [
            "Sources/CherryCore/CardRelations.swift",
            "Sources/CherryFlow/AppModel+CardRelations.swift",
            "Sources/CherryFlow/CardRelationsSection.swift",
        ]
        for path in files {
            let lines = try sourceLines(path)
            #expect(unlocalizedLiterals(in: lines).isEmpty, "Unlocalized literals in \(path)")
            let allow = path == "Sources/CherryCore/CardRelations.swift" ? "CardRelations" : "None"
            #expect(untranslatedSentences(in: lines, allow: allow).isEmpty, "Untranslated sentences in \(path)")
        }
        let catalog = packageRoot.appendingPathComponent("Sources/CherryFlow/Resources/CardRelations.xcstrings")
        let data = try Data(contentsOf: catalog)
        #expect(catalogProblems(data).isEmpty)
    }
}
