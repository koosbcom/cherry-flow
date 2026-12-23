import CherryCore
import Testing
@testable import CherryFlow

@Suite @MainActor struct CardRelationsPanelTests {
    @Test("CF-506 switching repositories filters the picker and saves the selected repository")
    func switchReposAndSave() async throws {
        let model = AppModel(sample: true)
        await model.start()?.value
        let task = try #require(model.task("sample-1"))
        model.openTask = task.id
        model.beginEditingCardRelations(for: task)
        let initialDraft = try #require(model.cardRelationsDraft(for: task.id))
        let initialDependencies = model.cardRelationDependencyPickerOptions(for: task, excluding: initialDraft.dependencies)

        var currentRepos = initialDraft.repos
        for repo in ["acme/mobile", "acme/storefront", "acme/billing"] {
            for current in currentRepos {
                model.removeCardRelationRepo(current, from: task.id)
            }
            let available = model.cardRelationRepoPickerOptions(for: task, excluding: [])
            #expect((available.project + available.other).contains(repo))
            model.addCardRelationRepo(repo, to: task.id)

            let draft = try #require(model.cardRelationsDraft(for: task.id))
            #expect(draft.repos == [repo])
            let repos = model.cardRelationRepoPickerOptions(for: task, excluding: draft.repos)
            #expect(!(repos.project + repos.other).contains(repo))
            let dependencies = model.cardRelationDependencyPickerOptions(for: task, excluding: draft.dependencies)
            #expect(dependencies.project == initialDependencies.project)
            #expect(dependencies.other == initialDependencies.other)
            #expect(model.liveCardRelationsValidationProblem(for: task) == nil)
            currentRepos = draft.repos
        }

        model.saveCardRelations(for: task)
        #expect(model.cardRelationsDraft(for: task.id) == nil)
        #expect(model.displayedCardRepos(for: task) == ["acme/billing"])
    }
}
