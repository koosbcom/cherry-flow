import Foundation
import Testing
@testable import CherryCore

@Suite struct CardRelationsTests {
    private func relationsCard(_ id: String, shortLink: String, name: String, desc: String = "Repo: sample/web\nDepends on: none") -> TrelloCard {
        TrelloCard(id: id, shortLink: shortLink, name: name, desc: desc, lastActivity: noon)
    }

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

    @Test("F1 editing a card with CRLF line endings preserves the entire body, headings, and project rules")
    func crlfPreservesFullBody() {
        let desc = [
            "Repo: sample/web",
            "Depends on: none",
            "",
            "## Goal",
            "Keep every single line of this body intact.",
            "",
            "## Acceptance criteria",
            "- First item",
            "- Second item",
            "",
            "## Project rules",
            "",
            "<project-rules version=\"1\">",
            "Always keep rules.",
            "</project-rules>",
        ].joined(separator: "\r\n")

        let lists = [TrelloList(name: "To Do", cards: [
            relationsCard("CF-1", shortLink: "aaaa1111", name: "[Demo] Dep"),
            relationsCard("CF-2", shortLink: "bbbb2222", name: "[Demo] CRLF card", desc: desc),
        ])]
        let context = CardDependencyContext(cardID: "CF-2", cardShortLink: "bbbb2222", lists: lists)

        var draft = CardRelationsDraft(desc: desc)
        #expect(draft.repos == ["sample/web"])
        #expect(draft.dependencies == [])
        let ok_1 = draft.addRepo("sample/api")
        #expect(ok_1)
        let ok_2 = draft.addDependency("CF-1", context: context)
        #expect(ok_2)

        let prepared = draft.prepareSave(desc: desc, list: .toDo, context: context)
        guard case .success(let updated) = prepared else {
            Issue.record("Expected CRLF prepareSave to succeed")
            return
        }
        #expect(updated.contains("## Goal"))
        #expect(updated.contains("Keep every single line of this body intact."))
        #expect(updated.contains("## Acceptance criteria"))
        #expect(updated.contains("- Second item"))
        #expect(updated.contains("<project-rules version=\"1\">"))
        #expect(cardRepos(updated) == ["sample/web", "sample/api"])
        #expect(cardDependencies(updated) == ["CF-1"])
        #expect(dependencies(updated) == ["CF-1"])
    }

    @Test("F2 body Repo: examples and leading fenced Depends on: blocks never leak or hide header metadata")
    func consistentHeaderBoundariesAcrossReadEditAndReopen() {
        // Part A: Repo: example in body must not appear or reappear after removing the header repo in Backlog.
        let bodyRepoExample = """
        Repo: sample/web
        Depends on: none

        ## Goal
        Example card format:
        Repo: sample/example
        """
        #expect(cardRepos(bodyRepoExample) == ["sample/web"])
        var draftA = CardRelationsDraft(desc: bodyRepoExample)
        #expect(draftA.repos == ["sample/web"])
        draftA.removeRepo("sample/web")
        let ctxA = CardDependencyContext(cardID: "CF-20", cardShortLink: "CF-20", lists: [])
        let savedA = draftA.prepareSave(desc: bodyRepoExample, list: .backlog, context: ctxA)
        guard case .success(let updatedA) = savedA else {
            Issue.record("Expected Backlog repo removal to succeed")
            return
        }
        #expect(updatedA.contains("Repo: sample/example"))
        #expect(cardRepos(updatedA) == [])
        #expect(CardRelationsDraft(desc: updatedA).repos == [])

        // Part B: Fenced code block before real header must not hide newly-saved Depends on: or Repo:.
        let fencedBeforeHeader = """
        ```
        Repo: sample/fenced
        Depends on: none
        ```
        Repo: sample/web
        Depends on: none

        ## Goal
        Real body
        """
        let lists = [TrelloList(name: "To Do", cards: [
            relationsCard("CF-10", shortLink: "aaaa1111", name: "[Demo] Base"),
            relationsCard("CF-21", shortLink: "bbbb2222", name: "[Demo] Fenced", desc: fencedBeforeHeader),
        ])]
        let ctxB = CardDependencyContext(cardID: "CF-21", cardShortLink: "bbbb2222", lists: lists)
        #expect(cardRepos(fencedBeforeHeader) == ["sample/web"])
        #expect(cardDependencies(fencedBeforeHeader) == [])
        #expect(dependencies(fencedBeforeHeader) == [])

        var draftB = CardRelationsDraft(desc: fencedBeforeHeader)
        let ok_3 = draftB.addDependency("CF-10", context: ctxB)
        #expect(ok_3)
        let savedB = draftB.prepareSave(desc: fencedBeforeHeader, list: .toDo, context: ctxB)
        guard case .success(let updatedB) = savedB else {
            Issue.record("Expected fenced header edit to succeed")
            return
        }
        #expect(updatedB.contains("```\nRepo: sample/fenced\nDepends on: none\n```"))
        #expect(cardDependencies(updatedB) == ["CF-10"])
        #expect(dependencies(updatedB) == ["CF-10"])
        #expect(CardRelationsDraft(desc: updatedB).dependencies == ["CF-10"])
        let reopenedLists = [TrelloList(name: "To Do", cards: [
            relationsCard("CF-10", shortLink: "aaaa1111", name: "[Demo] Base"),
            relationsCard("CF-21", shortLink: "bbbb2222", name: "[Demo] Fenced", desc: updatedB),
        ])]
        let snap = buildSnapshot(trello: reopenedLists, dispatcher: DispatcherData(), t3: nil, now: noon)
        let task = snap.tasks.first { $0.id == "CF-21" }
        #expect(task?.cardRepos == ["sample/web"])
        #expect(task?.dependsOn == ["CF-10"])
    }

    @Test("F3 multiple Repo: lines keep Path: and Spec: metadata for every retained repository")
    func preservesPathAndSpecAcrossMultipleRepoLines() {
        let desc = """
        Repo: sample/web · Path: apps/web · Spec: specs/web.md
        Repo: sample/api · Path: services/api · Spec: specs/api.md
        Repo: sample/worker · Path: workers/jobs
        Depends on: none

        ## Goal
        Multi-repo card
        """
        #expect(cardRepos(desc) == ["sample/web", "sample/api", "sample/worker"])

        // Adding a fourth repo keeps Path:/Spec: on all three existing repos.
        let added = updatingCardRelations(
            in: desc,
            repos: ["sample/web", "sample/api", "sample/worker", "sample/shared"],
            dependencies: [],
            reposChanged: true,
            dependenciesChanged: false
        )
        #expect(added.contains("Repo: sample/web · Path: apps/web · Spec: specs/web.md"))
        #expect(added.contains("Repo: sample/api · Path: services/api · Spec: specs/api.md"))
        #expect(added.contains("Repo: sample/worker · Path: workers/jobs"))
        #expect(added.contains("Repos: sample/web, sample/api, sample/worker, sample/shared"))
        #expect(cardRepos(added) == ["sample/web", "sample/api", "sample/worker", "sample/shared"])

        // Removing the first repo still preserves Path:/Spec: on the second and third repos.
        let narrowed = updatingCardRelations(
            in: desc,
            repos: ["sample/api", "sample/worker"],
            dependencies: [],
            reposChanged: true,
            dependenciesChanged: false
        )
        #expect(!narrowed.contains("sample/web"))
        #expect(narrowed.contains("Repo: sample/api · Path: services/api · Spec: specs/api.md"))
        #expect(narrowed.contains("Repo: sample/worker · Path: workers/jobs"))
        #expect(cardRepos(narrowed) == ["sample/api", "sample/worker"])
    }

    @Test("F4 3-way reconciliation merges independent concurrent edits and keeps draft on conflicts")
    func reconcilesConcurrentEditsAndDetectsConflicts() {
        let initialDesc = "Repo: sample/web\nDepends on: none\n\n## Goal\nBody"
        let lists = [TrelloList(name: "To Do", cards: [
            relationsCard("CF-1", shortLink: "aaaa1111", name: "[Demo] Dep 1"),
            relationsCard("CF-2", shortLink: "bbbb2222", name: "[Demo] Dep 2"),
            relationsCard("CF-3", shortLink: "cccc3333", name: "[Demo] Target", desc: initialDesc),
        ])]
        let ctx = CardDependencyContext(cardID: "CF-3", cardShortLink: "cccc3333", lists: lists)

        // Independent repo additions: draft adds sample/api while concurrent writer added sample/worker.
        var draft = CardRelationsDraft(desc: initialDesc)
        let ok_4 = draft.addRepo("sample/api")
        #expect(ok_4)
        let concurrentDesc = "Repo: sample/web\nRepos: sample/web, sample/worker\nDepends on: none\n\n## Goal\nBody"
        let merged = draft.prepareSave(desc: concurrentDesc, list: .toDo, context: ctx, reconcile: true)
        guard case .success(let updatedDesc) = merged else {
            Issue.record("Expected independent repo additions to merge cleanly")
            return
        }
        #expect(cardRepos(updatedDesc) == ["sample/web", "sample/worker", "sample/api"])

        // Independent field edits: draft edits dependencies while remote added sample/worker.
        var depDraft = CardRelationsDraft(desc: initialDesc)
        let ok_5 = depDraft.addDependency("CF-1", context: ctx)
        #expect(ok_5)
        let depMerged = depDraft.prepareSave(desc: concurrentDesc, list: .toDo, context: ctx, reconcile: true)
        guard case .success(let depUpdated) = depMerged else {
            Issue.record("Expected independent dependency edit to preserve remote repo")
            return
        }
        #expect(cardRepos(depUpdated) == ["sample/web", "sample/worker"])
        #expect(cardDependencies(depUpdated) == ["CF-1"])

        // Conflict: both sides change the primary repository to different values -> conflict & draft preserved.
        var conflicting = CardRelationsDraft(desc: initialDesc)
        conflicting.removeRepo("sample/web")
        let ok_6 = conflicting.addRepo("sample/api")
        #expect(ok_6)
        let remotePrimaryChanged = "Repo: sample/worker\nDepends on: none\n\n## Goal\nBody"
        let conflictResult = conflicting.prepareSave(desc: remotePrimaryChanged, list: .toDo, context: ctx, reconcile: true)
        if case .failure(.conflict(let msg)) = conflictResult {
            #expect(!msg.isEmpty)
        } else {
            Issue.record("Expected primary repository conflict, got \(conflictResult)")
        }
        #expect(conflicting.repos == ["sample/api"])
        #expect(conflicting.saveError != nil)
    }

    @Test("F5 draft keys bind pending edits to board origin so identical card numbers never collide across boards")
    func draftKeysIsolateSameCardNumberAcrossBoards() {
        let originA = CardRelationsOrigin(
            folder: "/tmp/board-a",
            store: .cherry(socket: "/tmp/a.sock"),
            trelloStore: .cherry(socket: "/tmp/a.sock"),
            boardID: "board-a",
            canonicalBoardID: "canon-a",
            sample: false
        )
        let originB = CardRelationsOrigin(
            folder: "/tmp/board-b",
            store: .cherry(socket: "/tmp/b.sock"),
            trelloStore: .cherry(socket: "/tmp/b.sock"),
            boardID: "board-b",
            canonicalBoardID: "canon-b",
            sample: false
        )
        let keyA = CardRelationsDraftKey(origin: originA, cardID: "CF-12")
        let keyB = CardRelationsDraftKey(origin: originB, cardID: "CF-12")
        #expect(keyA != keyB)

        var drafts: [CardRelationsDraftKey: CardRelationsDraft] = [:]
        var draftA = CardRelationsDraft(desc: "Repo: board-a/app\nDepends on: none")
        let ok_7 = draftA.addRepo("board-a/api")
        #expect(ok_7)
        drafts[keyA] = draftA

        #expect(drafts[keyB] == nil)
        #expect(drafts[keyA]?.repos == ["board-a/app", "board-a/api"])
    }

    @Test("F6 single-card update and board read reconciliation prevent stale polls from reverting saved edits")
    func singleCardUpdateAndStalePollGuard() {
        let origin = CardRelationsOrigin(
            folder: "/tmp/board",
            store: .cherry(socket: "/tmp/agent.sock"),
            trelloStore: .cherry(socket: "/tmp/agent.sock"),
            boardID: "b1",
            canonicalBoardID: "b1",
            sample: false
        )
        let currentBoard = [TrelloList(name: "To Do", cards: [
            relationsCard("CF-1", shortLink: "aaaa1111", name: "[Demo] Card 1", desc: "Repo: sample/web\nDepends on: none"),
            relationsCard("CF-2", shortLink: "bbbb2222", name: "[Demo] Card 2", desc: "Repo: sample/other-newer\nDepends on: none"),
        ])]
        // Applying saved desc to CF-1 leaves CF-2's newer state untouched.
        let updatedBoard = applyingCardDescription("Repo: sample/web\nRepos: sample/web, sample/api\nDepends on: none", to: currentBoard, cardID: "CF-1")
        #expect(cardRepos(updatedBoard[0].cards[0].desc) == ["sample/web", "sample/api"])
        #expect(cardRepos(updatedBoard[0].cards[1].desc) == ["sample/other-newer"])

        // A stale poll started before the save (readSeq 0 < saved seq 1) must not revert CF-1.
        let key = CardRelationsDraftKey(origin: origin, cardID: "CF-1")
        var saved: [CardRelationsDraftKey: SavedCardDescription] = [
            key: SavedCardDescription(origin: origin, cardID: "CF-1", desc: "Repo: sample/web\nRepos: sample/web, sample/api\nDepends on: none", seq: 1)
        ]
        let stalePoll = [TrelloList(name: "To Do", cards: [
            relationsCard("CF-1", shortLink: "aaaa1111", name: "[Demo] Card 1", desc: "Repo: sample/web\nDepends on: none"),
            relationsCard("CF-2", shortLink: "bbbb2222", name: "[Demo] Card 2", desc: "Repo: sample/other-newer\nDepends on: none"),
        ])]
        let afterStale = reconcileBoardRead(lists: stalePoll, readSeq: 0, origin: origin, saved: &saved)
        #expect(afterStale.hadPendingNewerWrites == true)
        #expect(cardRepos(afterStale.lists[0].cards[0].desc) == ["sample/web", "sample/api"])
        #expect(saved[key] != nil)

        // A fresh poll started after the save (readSeq 1 >= saved seq 1) supersedes and clears the overlay.
        let freshPoll = [TrelloList(name: "To Do", cards: [
            relationsCard("CF-1", shortLink: "aaaa1111", name: "[Demo] Card 1", desc: "Repo: sample/web\nRepos: sample/web, sample/api\nDepends on: none"),
        ])]
        let afterFresh = reconcileBoardRead(lists: freshPoll, readSeq: 1, origin: origin, saved: &saved)
        #expect(afterFresh.hadPendingNewerWrites == false)
        #expect(saved[key] == nil)
    }

    @Test("F7 archived dependencies do not block repo-only edits and resolve cleanly when provided by CherryAgent")
    func archivedDependenciesPreservedAndResolved() {
        let desc = "Repo: sample/web\nDepends on: T1 CF-9\n\n## Goal\nCard depending on archived CF-9"
        let openLists = [TrelloList(name: "To Do", cards: [
            relationsCard("CF-10", shortLink: "aaaa1111", name: "[Demo] Open peer"),
            relationsCard("CF-20", shortLink: "bbbb2222", name: "[Demo] Current", desc: desc),
        ])]
        let ctxWithoutArchived = CardDependencyContext(cardID: "CF-20", cardShortLink: "bbbb2222", lists: openLists)
        #expect(!ctxWithoutArchived.isKnown("CF-9"))

        // Editing only repositories preserves untouched archived dependency CF-9 without blocking.
        var repoOnlyDraft = CardRelationsDraft(desc: desc)
        let ok_8 = repoOnlyDraft.addRepo("sample/api")
        #expect(ok_8)
        #expect(repoOnlyDraft.liveValidationProblem(desc: desc, list: .toDo, context: ctxWithoutArchived) == nil)
        let repoSaved = repoOnlyDraft.prepareSave(desc: desc, list: .toDo, context: ctxWithoutArchived, reconcile: true)
        guard case .success(let repoUpdated) = repoSaved else {
            Issue.record("Expected repo-only edit with archived dependency to succeed")
            return
        }
        #expect(cardRepos(repoUpdated) == ["sample/web", "sample/api"])
        #expect(cardDependencies(repoUpdated) == ["CF-9"])

        // Adding another open dependency CF-10 also preserves pre-existing archived CF-9.
        var addPeerDraft = CardRelationsDraft(desc: desc)
        let ok_9 = addPeerDraft.addDependency("CF-10", context: ctxWithoutArchived)
        #expect(ok_9)
        let peerSaved = addPeerDraft.prepareSave(desc: desc, list: .toDo, context: ctxWithoutArchived, reconcile: true)
        guard case .success(let peerUpdated) = peerSaved else {
            Issue.record("Expected adding open dependency alongside archived CF-9 to succeed")
            return
        }
        #expect(cardDependencies(peerUpdated) == ["CF-9", "CF-10"])

        // Adding a NEW archived dependency CF-8 requests lookup and succeeds once ResolvedCardInfo is supplied.
        var newArchivedDraft = CardRelationsDraft(desc: "Repo: sample/web\nDepends on: none")
        newArchivedDraft.dependencyInput = "CF-8"
        #expect(newArchivedDraft.unresolvedDependenciesNeedingLookup(context: ctxWithoutArchived) == ["CF-8"])
        let archivedInfo = ResolvedCardInfo(id: "CF-8", shortLink: "Arch8888", name: "[Demo] Archived prerequisite", closed: true, idBoard: "b1")
        let ctxWithArchived = CardDependencyContext(cardID: "CF-20", cardShortLink: "bbbb2222", lists: openLists, resolvedCards: [archivedInfo])
        #expect(ctxWithArchived.isKnown("CF-8"))
        #expect(ctxWithArchived.isKnown("Arch8888"))
        #expect(ctxWithArchived.resolve("Arch8888") == "CF-8")
        let archivedSaved = newArchivedDraft.prepareSave(desc: "Repo: sample/web\nDepends on: none", list: .toDo, context: ctxWithArchived)
        guard case .success(let archivedUpdated) = archivedSaved else {
            Issue.record("Expected saving resolved archived dependency to succeed")
            return
        }
        #expect(cardDependencies(archivedUpdated) == ["CF-8"])
    }

    @Test("F8 short links resolve with exact case sensitivity matching CherryAgent")
    func shortLinksAreCaseSensitive() {
        let lists = [TrelloList(name: "To Do", cards: [
            relationsCard("CF-10", shortLink: "aBcD1234", name: "[Demo] Target"),
            relationsCard("CF-20", shortLink: "xYzW5678", name: "[Demo] Editor", desc: "Repo: sample/web\nDepends on: none"),
        ])]
        let ctx = CardDependencyContext(cardID: "CF-20", cardShortLink: "xYzW5678", lists: lists)

        // Exact case matches and resolves to CF-10.
        #expect(ctx.isKnown("aBcD1234"))
        #expect(ctx.resolve("aBcD1234") == "CF-10")
        #expect(normalizeCardDependency("aBcD1234", context: ctx) == "CF-10")

        // Wrong case must NOT match or normalize to CF-10.
        #expect(!ctx.isKnown("AbCd1234"))
        #expect(ctx.resolve("AbCd1234") == nil)
        #expect(normalizeCardDependency("AbCd1234", context: ctx) == "AbCd1234")
        #expect(cardDependencyProblem("AbCd1234", existing: [], context: ctx) != nil)

        var draft = CardRelationsDraft(desc: "Repo: sample/web\nDepends on: none")
        let ok_10 = draft.addDependency("AbCd1234", context: ctx)
        #expect(!ok_10)
        #expect(draft.dependencies.isEmpty)
        let ok_11 = draft.addDependency("aBcD1234", context: ctx)
        #expect(ok_11)
        #expect(draft.dependencies == ["CF-10"])

        // CF-N prefix remains case-insensitive.
        #expect(ctx.isKnown("cf-10"))
        #expect(ctx.resolve("cf-10") == "CF-10")
    }

    @Test("F9 changing primary repository to an unconfigured repo in To Do or Ready is blocked while keeping draft")
    func unconfiguredPrimaryRepoBlockedInToDoAndReady() {
        let served: Set<String> = ["sample/web", "sample/api"]
        let desc = "Repo: sample/web\nDepends on: none\n\n## Goal\nBody"
        let ctx = CardDependencyContext(cardID: "CF-30", cardShortLink: "CF-30", lists: [])

        // Replacing primary repo with an unconfigured repo in Ready fails and preserves draft.
        var readyDraft = CardRelationsDraft(desc: desc)
        readyDraft.removeRepo("sample/web")
        let ok_12 = readyDraft.addRepo("other/unconfigured")
        #expect(ok_12)
        #expect(readyDraft.liveValidationProblem(desc: desc, list: .ready, context: ctx, servedRepos: served) != nil)
        let readyResult = readyDraft.prepareSave(desc: desc, list: .ready, context: ctx, servedRepos: served)
        if case .failure(.validation(let msg)) = readyResult {
            #expect(msg.contains("other/unconfigured"))
        } else {
            Issue.record("Expected Ready unconfigured primary repo to fail validation")
        }
        #expect(readyDraft.repos == ["other/unconfigured"])

        // Same restriction applies in To Do.
        var todoDraft = CardRelationsDraft(desc: desc)
        todoDraft.removeRepo("sample/web")
        let ok_13 = todoDraft.addRepo("other/unconfigured")
        #expect(ok_13)
        if case .success = todoDraft.prepareSave(desc: desc, list: .toDo, context: ctx, servedRepos: served) {
            Issue.record("Expected To Do unconfigured primary repo to fail validation")
        }

        // Keeping a configured primary repo (even with an unconfigured secondary) is allowed in Ready.
        var secondaryDraft = CardRelationsDraft(desc: desc)
        let ok_14 = secondaryDraft.addRepo("other/unconfigured")
        #expect(ok_14)
        if case .failure(let err) = secondaryDraft.prepareSave(desc: desc, list: .ready, context: ctx, servedRepos: served) {
            Issue.record("Expected configured primary + unconfigured secondary to succeed, got \(err)")
        }

        // Backlog cards are not blocked by dispatcher servedRepos.
        var backlogDraft = CardRelationsDraft(desc: desc)
        backlogDraft.removeRepo("sample/web")
        let ok_15 = backlogDraft.addRepo("other/unconfigured")
        #expect(ok_15)
        if case .failure(let err) = backlogDraft.prepareSave(desc: desc, list: .backlog, context: ctx, servedRepos: served) {
            Issue.record("Expected Backlog unconfigured repo to succeed, got \(err)")
        }
    }

    @Test("F1 mixed LF and CRLF card preserves the exact original line separator of every line outside edited fields")
    func mixedLineEndingsPreservePerLineSeparators() {
        let desc = "Repo: sample/web\r\nDepends on: none\n\n## Goal\r\nFirst body line with LF\nSecond body line with CRLF\r\nThird body line without trailing newline"
        let lists = [TrelloList(name: "To Do", cards: [
            relationsCard("CF-1", shortLink: "aaaa1111", name: "[Demo] Dep"),
            relationsCard("CF-2", shortLink: "bbbb2222", name: "[Demo] Mixed", desc: desc),
        ])]
        let ctx = CardDependencyContext(cardID: "CF-2", cardShortLink: "bbbb2222", lists: lists)

        var draft = CardRelationsDraft(desc: desc)
        let addedRepo = draft.addRepo("sample/api")
        #expect(addedRepo)
        let addedDep = draft.addDependency("CF-1", context: ctx)
        #expect(addedDep)
        let prepared = draft.prepareSave(desc: desc, list: .toDo, context: ctx)
        guard case .success(let updated) = prepared else {
            Issue.record("Expected mixed-ending prepareSave to succeed")
            return
        }
        let expectedBodySuffix = "\n## Goal\r\nFirst body line with LF\nSecond body line with CRLF\r\nThird body line without trailing newline"
        #expect(updated.hasSuffix(expectedBodySuffix))
        #expect(cardRepos(updated) == ["sample/web", "sample/api"])
        #expect(cardDependencies(updated) == ["CF-1"])
    }

    @Test("F2 multiple Depends on: header lines produce identical dependencies in editor and board logic")
    func multipleDependsOnHeaderLinesMatchInEditorAndBoard() {
        let desc = """
        Repo: sample/web
        Depends on: D1 CF-10
        Depends on: D2 CF-11

        ## Goal
        Depends on two cards across two header lines.
        """
        #expect(cardDependencies(desc) == ["CF-10", "CF-11"])
        #expect(dependencies(desc) == ["CF-10", "CF-11"])
        #expect(CardRelationsDraft(desc: desc).dependencies == ["CF-10", "CF-11"])

        // Board snapshot stuckReason must see CF-11 from the second Depends on: line too.
        let listsMissingSecond = [TrelloList(name: "To Do", cards: [
            relationsCard("CF-10", shortLink: "aaaa1111", name: "[Demo] First"),
            relationsCard("CF-20", shortLink: "bbbb2222", name: "[Demo] Target", desc: desc),
        ])]
        let snapMissing = buildSnapshot(trello: listsMissingSecond, dispatcher: DispatcherData(), t3: nil, now: noon)
        #expect(snapMissing.tasks.first { $0.id == "CF-20" }?.stuck != nil)

        let listsWithBoth = [TrelloList(name: "To Do", cards: [
            relationsCard("CF-10", shortLink: "aaaa1111", name: "[Demo] First"),
            relationsCard("CF-11", shortLink: "cccc3333", name: "[Demo] Second"),
            relationsCard("CF-20", shortLink: "bbbb2222", name: "[Demo] Target", desc: desc),
        ])]
        let snapBoth = buildSnapshot(trello: listsWithBoth, dispatcher: DispatcherData(), t3: nil, now: noon)
        #expect(snapBoth.tasks.first { $0.id == "CF-20" }?.stuck == nil)
        #expect(snapBoth.tasks.first { $0.id == "CF-20" }?.dependsOn == ["CF-10", "CF-11"])
    }

    @Test("F3 duplicate Repo: lines for the same repo with distinct Path: and Spec: preserve both pairs")
    func preservesMultiplePathSpecPairsForSameRepo() {
        let desc = """
        Repo: sample/web · Path: apps/admin · Spec: specs/admin.md
        Repo: sample/web · Path: apps/store · Spec: specs/store.md
        Depends on: none

        ## Goal
        Keep both Path/Spec pairs.
        """
        #expect(cardRepos(desc) == ["sample/web"])

        let added = updatingCardRelations(
            in: desc,
            repos: ["sample/web", "sample/api"],
            dependencies: [],
            reposChanged: true,
            dependenciesChanged: false
        )
        #expect(added.contains("Repo: sample/web · Path: apps/admin · Spec: specs/admin.md"))
        #expect(added.contains("Repo: sample/web · Path: apps/store · Spec: specs/store.md"))
        #expect(added.contains("Repos: sample/web, sample/api"))
        #expect(cardRepos(added) == ["sample/web", "sample/api"])

        // Even when sample/web becomes a secondary repo, both Path/Spec pairs are preserved.
        let secondary = updatingCardRelations(
            in: desc,
            repos: ["sample/api", "sample/web"],
            dependencies: [],
            reposChanged: true,
            dependenciesChanged: false
        )
        #expect(secondary.contains("Repo: sample/api"))
        #expect(secondary.contains("Repo: sample/web · Path: apps/admin · Spec: specs/admin.md"))
        #expect(secondary.contains("Repo: sample/web · Path: apps/store · Spec: specs/store.md"))
        #expect(secondary.contains("Repos: sample/api, sample/web"))
    }

    @Test("F4 removing a repository concurrently promoted to primary conflicts instead of promoting a third repo")
    func removingConcurrentlyPromotedPrimaryConflicts() {
        let initialDesc = """
        Repo: sample/web
        Repos: sample/web, sample/api, sample/worker
        Depends on: none
        """
        let ctx = CardDependencyContext(cardID: "CF-40", cardShortLink: "CF-40", lists: [])

        // Draft removes sample/api while remote removed sample/web (promoting sample/api to primary).
        var draft = CardRelationsDraft(desc: initialDesc)
        draft.removeRepo("sample/api")
        let remotePromoted = """
        Repo: sample/api
        Repos: sample/api, sample/worker
        Depends on: none
        """
        let result = draft.prepareSave(desc: remotePromoted, list: .ready, context: ctx, reconcile: true)
        if case .failure(.conflict(let msg)) = result {
            #expect(!msg.isEmpty)
        } else {
            Issue.record("Expected conflict when draft removes newly promoted primary repo, got \(result)")
        }
        #expect(draft.repos == ["sample/web", "sample/worker"])
        #expect(draft.saveError != nil)
    }

    @Test("F10 removing the only local repo in Ready succeeds when reconciled with a concurrent valid repo addition")
    func removingOnlyLocalRepoInReadyReconcilesWithConcurrentAddition() {
        let served: Set<String> = ["sample/web", "sample/api"]
        let initialDesc = "Repo: sample/web\nDepends on: none\n\n## Goal\nBody"
        let freshDesc = "Repo: sample/web\nRepos: sample/web, sample/api\nDepends on: none\n\n## Goal\nBody"
        let ctx = CardDependencyContext(cardID: "CF-41", cardShortLink: "CF-41", lists: [])

        var draft = CardRelationsDraft(desc: initialDesc)
        draft.removeRepo("sample/web")
        #expect(draft.repos.isEmpty)
        // Reconciling with the fresh board before validating Ready's repo requirement succeeds with sample/api.
        let prepared = draft.prepareSave(desc: freshDesc, list: .ready, context: ctx, servedRepos: served, reconcile: true)
        guard case .success(let updated) = prepared else {
            Issue.record("Expected reconciled Ready edit to succeed with concurrently added sample/api, got \(prepared)")
            return
        }
        #expect(cardRepos(updated) == ["sample/api"])
    }

    @Test("F11 archived card dependencies participate in direct and transitive cycle detection")
    func archivedCardDependenciesDetectCycles() {
        let openLists = [TrelloList(name: "To Do", cards: [
            relationsCard("CF-2", shortLink: "bbbb2222", name: "[Demo] Open card", desc: "Repo: sample/web\nDepends on: none"),
        ])]
        // Direct cycle: archived CF-1 depends on CF-2.
        let archivedDirect = ResolvedCardInfo(
            id: "CF-1",
            shortLink: "aaaa1111",
            name: "[Demo] Archived card",
            desc: "Repo: sample/web\nDepends on: D1 CF-2",
            closed: true,
            idBoard: "b1"
        )
        let ctxDirect = CardDependencyContext(cardID: "CF-2", cardShortLink: "bbbb2222", lists: openLists, resolvedCards: [archivedDirect])
        #expect(ctxDirect.isKnown("CF-1"))
        #expect(ctxDirect.wouldCycle(adding: "CF-1"))
        var draftDirect = CardRelationsDraft(desc: "Repo: sample/web\nDepends on: none")
        let addedDirect = draftDirect.addDependency("CF-1", context: ctxDirect)
        #expect(!addedDirect)
        #expect(draftDirect.dependencyError != nil)

        // Transitive cycle through two archived cards: CF-2 -> CF-10(archived) -> CF-9(archived) -> CF-2.
        let archivedHop1 = ResolvedCardInfo(id: "CF-10", shortLink: "cccc1010", name: "[Demo] Hop 1", desc: "Depends on: D1 CF-9", closed: true, idBoard: "b1")
        let archivedHop2 = ResolvedCardInfo(id: "CF-9", shortLink: "dddd0909", name: "[Demo] Hop 2", desc: "Depends on: D1 CF-2", closed: true, idBoard: "b1")
        let ctxTransitive = CardDependencyContext(cardID: "CF-2", cardShortLink: "bbbb2222", lists: openLists, resolvedCards: [archivedHop1, archivedHop2])
        #expect(ctxTransitive.wouldCycle(adding: "CF-10"))
    }

    @Test("F12 buildSnapshot treats CherryAgent-resolved archived cards as known and clears not-found stuck warning")
    func boardSnapshotClearsNotFoundWarningForResolvedArchivedDependency() {
        let openLists = [TrelloList(name: "To Do", cards: [
            relationsCard("CF-2", shortLink: "bbbb2222", name: "[Demo] Open card", desc: "Repo: sample/web\nDepends on: D1 CF-1"),
        ])]
        // Without CherryAgent resolution, archived CF-1 is unknown and triggers the stuck warning.
        let unresolvedSnap = buildSnapshot(trello: openLists, dispatcher: DispatcherData(), t3: nil, now: noon)
        #expect(unresolvedSnap.tasks.first { $0.id == "CF-2" }?.stuck != nil)

        // With CherryAgent-resolved archived CF-1 passed via resolvedCards, the warning clears.
        let resolvedSnap = buildSnapshot(trello: openLists, dispatcher: DispatcherData(), t3: nil, resolvedCards: ["CF-1", "aaaa1111"], now: noon)
        #expect(resolvedSnap.tasks.first { $0.id == "CF-2" }?.stuck == nil)
    }

    @Test("F2 CommonMark tilde fences, longer fences, and mixed backtick/tilde blocks behave identically across read and write")
    func commonMarkFencedCodeBlocksReadAndWrite() {
        // 1. Tilde fence (~~~ with 2 leading spaces) before real header
        let tildeDesc = """
          ~~~markdown
        Repo: sample/fenced-tilde
        Depends on: D1 CF-99
        ## Fake heading inside tilde fence
          ~~~  \t
        Repo: sample/web
        Depends on: none

        ## Goal
        Real body
        """
        #expect(cardRepos(tildeDesc) == ["sample/web"])
        #expect(cardDependencies(tildeDesc) == [])
        #expect(dependencies(tildeDesc) == [])
        let tildeUpdated = updatingCardRelations(
            in: tildeDesc,
            repos: ["sample/api"],
            dependencies: ["CF-10"],
            reposChanged: true,
            dependenciesChanged: true
        )
        #expect(tildeUpdated.contains("Repo: sample/fenced-tilde"))
        #expect(tildeUpdated.contains("Depends on: D1 CF-99"))
        #expect(cardRepos(tildeUpdated) == ["sample/api"])
        #expect(cardDependencies(tildeUpdated) == ["CF-10"])
        #expect(dependencies(tildeUpdated) == ["CF-10"])

        // 2. Longer 4-backtick fence containing inner 3-backtick fence and 3-backtick closer must not close early
        let longerFenceDesc = """
        ````markdown
        ```
        Repo: sample/inner-three
        Depends on: D1 CF-88
        ```
        ## Still inside 4-backtick fence
        Repo: sample/still-inside
        ````
        Repo: sample/web
        Depends on: D1 CF-10

        ## Goal
        Keep me
        """
        #expect(cardRepos(longerFenceDesc) == ["sample/web"])
        #expect(cardDependencies(longerFenceDesc) == ["CF-10"])
        #expect(dependencies(longerFenceDesc) == ["CF-10"])
        let longerUpdated = updatingCardRelations(
            in: longerFenceDesc,
            repos: ["sample/web", "sample/worker"],
            dependencies: ["CF-10", "CF-11"],
            reposChanged: true,
            dependenciesChanged: true
        )
        #expect(longerUpdated.contains("Repo: sample/inner-three"))
        #expect(longerUpdated.contains("Repo: sample/still-inside"))
        #expect(cardRepos(longerUpdated) == ["sample/web", "sample/worker"])
        #expect(cardDependencies(longerUpdated) == ["CF-10", "CF-11"])

        // 3. Mixed ``` inside ~~~ and ~~~ inside ```, plus backtick inline-code line (backtick in info string is NOT a fence)
        let mixedFenceDesc = """
        ~~~
        ```
        Repo: sample/inside-tilde
        Depends on: D1 CF-77
        ```
        ~~~
        ```text
        ~~~
        Repo: sample/inside-backtick
        Depends on: D1 CF-66
        ~~~
        ```
        ```inline`code```
        Repo: sample/web
        Depends on: D1 CF-10

        ## Goal
        Mixed fences
        """
        #expect(cardRepos(mixedFenceDesc) == ["sample/web"])
        #expect(cardDependencies(mixedFenceDesc) == ["CF-10"])
        #expect(dependencies(mixedFenceDesc) == ["CF-10"])
        let mixedUpdated = updatingCardRelations(
            in: mixedFenceDesc,
            repos: ["sample/core"],
            dependencies: ["CF-12"],
            reposChanged: true,
            dependenciesChanged: true
        )
        #expect(mixedUpdated.contains("Repo: sample/inside-tilde"))
        #expect(mixedUpdated.contains("Repo: sample/inside-backtick"))
        #expect(mixedUpdated.contains("```inline`code```"))
        #expect(cardRepos(mixedUpdated) == ["sample/core"])
        #expect(cardDependencies(mixedUpdated) == ["CF-12"])
        #expect(dependencies(mixedUpdated) == ["CF-12"])
    }

    @Test("F11 transitive dependency walk traverses open cards without network fetches and caps only fetches")
    func transitiveGraphWalkTraversesOpenChainWithoutConsumingFetchCap() async {
        // Chain of 6 open cards (by alternating id and shortLink) leading to 1 archived card CF-99 -> CF-10.
        let openCards: [TrelloCard] = [
            relationsCard("CF-10", shortLink: "Open0010", name: "[Demo] Start", desc: "Repo: sample/web\nDepends on: none"),
            relationsCard("CF-11", shortLink: "Open0011", name: "[Demo] Hop 1", desc: "Repo: sample/web\nDepends on: D1 Open0012"),
            relationsCard("CF-12", shortLink: "Open0012", name: "[Demo] Hop 2", desc: "Repo: sample/web\nDepends on: D1 CF-13"),
            relationsCard("CF-13", shortLink: "Open0013", name: "[Demo] Hop 3", desc: "Repo: sample/web\nDepends on: D1 Open0014"),
            relationsCard("CF-14", shortLink: "Open0014", name: "[Demo] Hop 4", desc: "Repo: sample/web\nDepends on: D1 CF-15"),
            relationsCard("CF-15", shortLink: "Open0015", name: "[Demo] Hop 5", desc: "Repo: sample/web\nDepends on: D1 CF-99"),
        ]
        let lists = [TrelloList(name: "To Do", cards: openCards)]
        // Even when archived CF-99 is present in dispatcher.cards, seeds still include CF-11 (known open card).
        var dispatcher = DispatcherData()
        dispatcher.cards["CF-99"] = CardState(shortLink: "Arch0099", phase: .done)
        let preliminary = CardDependencyContext(cardID: "CF-10", cardShortLink: "Open0010", lists: lists, dispatcher: dispatcher)

        var draft = CardRelationsDraft(desc: "Repo: sample/web\nDepends on: none")
        draft.dependencyInput = "CF-11"
        let seeds = cardDependencyTraversalSeeds(draft: draft, freshDesc: "Repo: sample/web\nDepends on: none", context: preliminary)
        #expect(seeds == ["CF-11"])

        var fetchedKeys: [String] = []
        let resolved = await resolveTransitiveCardDependencies(seeds: seeds, lists: lists, maxFetches: 1) { key in
            fetchedKeys.append(key)
            if key == "CF-99" || key == "Arch0099" {
                return ResolvedCardInfo(id: "CF-99", shortLink: "Arch0099", name: "[Demo] Archived tail", desc: "Depends on: D1 CF-10", closed: true, idBoard: "b1")
            }
            return nil
        }

        // Only the archived card was fetched; all 5 open hops used in-memory descriptions without consuming maxFetches=1.
        #expect(fetchedKeys == ["CF-99"])
        #expect(resolved.map(\.id) == ["CF-99"])

        let finalContext = CardDependencyContext(cardID: "CF-10", cardShortLink: "Open0010", lists: lists, dispatcher: dispatcher, resolvedCards: resolved)
        #expect(finalContext.wouldCycle(adding: "CF-11"))
    }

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
    @Test("CF-506 board index matches direct context, cycle checks, titles, task IDs, and dependency suggestions")
    func boardIndexParityWithDirectContext() {
        let lists = sampleLists() + [
            TrelloList(name: "Backlog", cards: [
                relationsCard("507f1f77bcf86cd799439011", shortLink: "AbCd1234", name: "[Storefront] Short-link card", desc: "Repo: acme/mobile\nDepends on: D1 CF-12"),
                relationsCard("507f1f77bcf86cd799439012", shortLink: "abcd1234", name: "[Storefront] Lowercase short-link", desc: "Repo: acme/mobile\nDepends on: none"),
            ]),
        ]
        let snapshot = buildSnapshot(trello: lists, dispatcher: DispatcherData(), t3: nil, now: noon)
        let archived = [
            ResolvedCardInfo(id: "CF-300", shortLink: "Arch0300", name: "[Billing] Archived dep", desc: "Depends on: D1 CF-10", closed: true, idBoard: "b1")
        ]
        let index = CardRelationsBoardIndex(lists: lists, tasks: snapshot.tasks, dispatcher: DispatcherData(), resolvedCards: archived)

        let directContext = CardDependencyContext(
            cardID: "CF-10",
            cardShortLink: "CF-10",
            lists: lists,
            dispatcher: DispatcherData(),
            resolvedCards: archived
        )
        let indexedContext = index.context(for: "CF-10", shortLink: "CF-10")
        #expect(indexedContext == directContext)

        // Compare the bulk cycle check with the original single-candidate check, including aliases.
        let refs = ["CF-10", "CF-11", "CF-12", "AbCd1234", "abcd1234", "CF-13", "CF-300", "Arch0300"]
        let cyclic = indexedContext.cyclicCandidateKeys()
        for ref in refs {
            #expect(cyclic.contains(cardDependencyKey(indexedContext.canonical(ref))) == directContext.wouldCycle(adding: ref))
        }
        let suggestions = cardRelationDependencySuggestions(
            project: "Storefront",
            tasks: snapshot.tasks,
            lists: lists,
            excluding: ["CF-13"],
            context: indexedContext
        )
        #expect(suggestions.project.map(\.id).contains("abcd1234"))
        #expect(!suggestions.project.map(\.id).contains("AbCd1234"))
        #expect(!suggestions.project.map(\.id).contains("CF-99"))
        #expect(!suggestions.other.map(\.id).contains("CF-13"))

        // Title, taskID, and known lookups including case-insensitive CF IDs, pasted tokens, short links, and archived cards.
        #expect(index.title(for: "cf-11") == "Payment retries")
        #expect(index.title(for: "D1 CF-11 merged") == "Payment retries")
        #expect(index.title(for: "AbCd1234") == "Short-link card")
        #expect(index.title(for: "abcd1234") == "Lowercase short-link")
        #expect(index.title(for: "CF-300") == "Archived dep")
        #expect(index.title(for: "Arch0300") == "Archived dep")
        #expect(index.taskID(for: "D1 cf-11 merged") == "CF-11")
        #expect(index.taskID(for: "AbCd1234") == "507f1f77bcf86cd799439011")
        #expect(index.taskID(for: "abcd1234") == "507f1f77bcf86cd799439012")
        #expect(index.taskID(for: "CF-300") == nil)
        #expect(index.isKnown("CF-300"))
        #expect(index.isKnown("Arch0300"))
        #expect(!index.isKnown("CF-9999"))

        // Board/project repo aggregation
        #expect(index.boardRepos.contains("acme/web"))
        #expect(index.boardRepos.contains("acme/mobile"))
        #expect(index.boardRepos.contains("acme/billing"))
        for project in ["Storefront", "Billing"] {
            let previousProjectRepos = Set(snapshot.tasks.filter { $0.project == project }.compactMap(\.repo))
            #expect((index.cardReposByProject[project] ?? []) == previousProjectRepos)
        }
    }

    @Test("CF-506 metadata header preserves CRLF and skips code fences and the card body")
    func metadataHeaderPreservesEdgeCases() {
        let crlfDesc = "```\r\nRepo: fake/inside\r\nDepends on: D1 CF-999\r\n```\r\nRepo: acme/api\r\nDepends on: D1 cf-12 merged\r\n\r\n## Goal\r\nRepo: ignored/body\r\nDepends on: D1 CF-888\r\n\r\n## Project rules\r\n\r\n<project-rules project=\"Storefront\">\r\nKeep rules\r\n</project-rules>"
        #expect(cardRepos(crlfDesc) == ["acme/api"])
        #expect(cardDependencies(crlfDesc) == ["CF-12"])
    }

    @Test("CF-506 switching repositories repeatedly on a large board stays fast and keeps selected repository data")
    func largeBoardRepoSwitchPerformanceAndData() {
        let longBody = String(repeating: "Detailed card specification line with acceptance notes and context.\n", count: 60)
        var cards: [TrelloCard] = []
        cards.reserveCapacity(400)
        for i in 1...400 {
            let repo = "acme/repo-\(i % 12)"
            let dep = i > 1 ? "D1 CF-\(i - 1)" : "none"
            let project = i % 3 == 0 ? "Billing" : "Storefront"
            let desc = "Repo: \(repo)\nDepends on: \(dep)\n\n## Goal\n\(longBody)"
            cards.append(relationsCard("CF-\(i)", shortLink: "CF-\(i)", name: "[\(project)] Task \(i)", desc: desc))
        }
        let lists = [TrelloList(name: "Backlog", cards: cards)]
        let snapshot = buildSnapshot(trello: lists, dispatcher: DispatcherData(), t3: nil, now: noon)
        let servedRepos = Set((0..<12).map { "acme/repo-\($0)" })

        let start = threadCPUTime()
        let index = CardRelationsBoardIndex(lists: lists, tasks: snapshot.tasks, dispatcher: DispatcherData())
        let targetCard = cards[0] // CF-1: all 399 other cards transitively depend on CF-1 (worst-case cycle graph)
        let context = index.context(for: targetCard.id, shortLink: targetCard.shortLink)
        var draft = CardRelationsDraft(desc: targetCard.desc)

        let depOptions = cardRelationDependencySuggestions(
            project: "Storefront",
            tasks: snapshot.tasks,
            lists: lists,
            excluding: draft.dependencies,
            context: context
        )
        #expect(depOptions.project.isEmpty && depOptions.other.isEmpty)

        for step in 0..<50 {
            let nextRepo = "acme/repo-\((step + 1) % 12)"
            for current in draft.repos {
                draft.removeRepo(current)
            }
            draft.addRepo(nextRepo)
            let repoOptions = cardRelationRepoSuggestions(
                projectRepos: Array(index.cardReposByProject["Storefront"] ?? []),
                otherRepos: Array(index.boardRepos),
                excluding: draft.repos
            )
            let liveProblem = draft.liveValidationProblem(
                desc: targetCard.desc,
                list: .backlog,
                context: context,
                servedRepos: servedRepos
            )
            #expect(liveProblem == nil)
            #expect(!repoOptions.project.contains(nextRepo))
            #expect(!repoOptions.other.contains(nextRepo))
        }

        let used = threadCPUTime() - start
        // About 1.5 s in a debug build on Linux. Checking each card for a cycle on its own, or indexing the board again for
        // every switch, takes about 20 s or more.
        #expect(used < .seconds(6), "Expected large-board repo switching to stay responsive, used \(used) of CPU time")

        // Final selected repository is persisted and preserves the card body and existing dependencies.
        let finalRepo = "acme/repo-2" // (49 + 1) % 12 == 2
        let saved = draft.prepareSave(
            desc: targetCard.desc,
            list: .backlog,
            context: context,
            servedRepos: servedRepos
        )
        guard case .success(let updatedDesc) = saved else {
            Issue.record("Expected repo switch save to succeed")
            return
        }
        #expect(cardRepos(updatedDesc) == [finalRepo])
        #expect(cardDependencies(updatedDesc).isEmpty)
        #expect(updatedDesc.contains("## Goal"))
    }

}

/// CPU time this thread has used. Unlike a wall clock, it does not count the time other tests hold the machine.
private func threadCPUTime() -> Duration {
    var time = timespec()
    clock_gettime(CLOCK_THREAD_CPUTIME_ID, &time)
    return .seconds(Int64(time.tv_sec)) + .nanoseconds(Int64(time.tv_nsec))
}
