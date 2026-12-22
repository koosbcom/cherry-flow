import Foundation
import Testing
@testable import CherryCore
@testable import CherryFlow

@Suite @MainActor struct CardDetailTests {
    @Test("CF-512 board selection, deep link and reopening all use the selected sample card")
    func openingDetails() throws {
        let model = AppModel(sample: true)
        model.start()
        let withComments = try #require(model.snapshot.tasks.first {
            !(model.comments[$0.id] ?? []).isEmpty && !(model.trelloCard($0.id)?.desc ?? "").isEmpty
        })
        let empty = try #require(model.snapshot.tasks.first {
            model.comments[$0.id] == nil && !(model.trelloCard($0.id)?.desc ?? "").isEmpty
        })

        model.openTask = withComments.id
        #expect(model.panelTask?.id == withComments.id)
        #expect(model.detailDescription(withComments.id) == model.trelloCard(withComments.id)?.desc)
        #expect(model.panelComments(withComments.id)?.comments == model.comments[withComments.id])
        #expect(model.panelComments(withComments.id)?.hasReadComments == true)

        model.open(try #require(URL(string: "cherryflow://card/\(empty.id)")))
        #expect(model.panelTask?.id == empty.id)
        #expect(model.detailDescription(empty.id) == model.trelloCard(empty.id)?.desc)
        #expect(model.panelComments(empty.id)?.comments == [])
        #expect(model.panelComments(empty.id)?.hasReadComments == true)

        model.openTask = nil
        model.open(try #require(URL(string: "cherryflow://card/\(withComments.id)")))
        #expect(model.panelTask?.id == withComments.id)
        #expect(model.detailDescription(withComments.id) == model.trelloCard(withComments.id)?.desc)
        #expect(model.panelComments(withComments.id)?.comments == model.comments[withComments.id])
    }

    @Test("CF-512 a saved relation edit immediately changes the panel description")
    func savedRelations() throws {
        let model = AppModel(sample: true)
        model.start()
        let task = try #require(model.snapshot.tasks.first)
        model.openTask = task.id
        let before = model.panelComments(task.id)
        let saved = "Repos: maple/frontend, maple/server\nDepends on: none\n\n## Goal\nEdited description"
        model.applySavedCardDescription(task.id, desc: saved, origin: model.currentCardRelationsOrigin)
        #expect(model.detailDescription(task.id) == saved)
        #expect(model.displayedCardRepos(for: task) == ["maple/frontend", "maple/server"])
        #expect(model.panelComments(task.id) == before)
    }
}
