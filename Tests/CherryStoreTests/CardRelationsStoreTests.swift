import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
import CherryCore
@testable import CherryStore

private let relationsNoon = Date(timeIntervalSince1970: 1_796_731_200)
private func relationsTID(_ minutesAgo: Double, _ tail: String) -> String {
    String(format: "%08x", Int(relationsNoon.timeIntervalSince1970 - minutesAgo * 60)) + tail
}
private final class RelationsClock: @unchecked Sendable {
    var t = relationsNoon
    func tick() -> Date { t += 1; return t }
}

private func route(_ router: Router, _ request: URLRequest) throws -> HTTPResponse {
    let routed = try #require(agentRoute(request))
    let parts = routed.target.split(separator: "?", maxSplits: 1)
    let query = parts.count > 1 ? formDecode(String(parts[1])) : [:]
    let headers = Dictionary(uniqueKeysWithValues: routed.headers.map { ($0.key.lowercased(), $0.value) })
    return router.handle(HTTPRequest(method: routed.method, path: String(parts[0]), query: query, headers: headers, body: routed.body))
}

@Suite struct CardRelationsStoreTests {
    @Test("AC2 & AC3 saving updated repositories and dependencies through CherryAgent persists and reappears on reopen")
    func saveAndReopenThroughStore() throws {
        let store = try Store(path: ":memory:", now: RelationsClock().tick)
        _ = try store.importBoard(Data("""
        {"id":"b1","lists":[{"id":"l-backlog","name":"Backlog","pos":1},{"id":"l-todo","name":"To Do","pos":2}],
         "cards":[
          {"id":"\(relationsTID(90, "aaaaaaaaaaaaaaaa"))","shortLink":"Aaaa1111","name":"[Shop] Base API","desc":"Repo: acme/api\\nDepends on: none\\n\\n## Acceptance criteria\\n- api ready","idList":"l-todo","pos":1},
          {"id":"\(relationsTID(60, "bbbbbbbbbbbbbbbb"))","shortLink":"Bbbb2222","name":"[Shop] Web checkout","desc":"Repo: acme/web · Path: src/web\\nDepends on: none\\n\\n## Acceptance criteria\\n- checkout works","idList":"l-todo","pos":2}]}
        """.utf8), actions: Data("[]".utf8))
        let router = Router(store: store, dispatcher: { nil })

        // Load initial board, open CF-2 draft, add a second repo and a dependency on CF-1, then save.
        let initialLists = try decodeLists(store.lists(shown: true))
        let initialCard = try #require(initialLists.flatMap(\.cards).first { $0.id == "CF-2" })
        var draft = CardRelationsDraft(desc: initialCard.desc)
        #expect(draft.repos == ["acme/web"])
        #expect(draft.dependencies == [])

        let context = CardDependencyContext(cardID: "CF-2", cardShortLink: "CF-2", lists: initialLists)
        let ok1 = draft.addRepo("acme/api")
        #expect(ok1)
        let ok2 = draft.addDependency("CF-1", context: context)
        #expect(ok2)

        let prepared = draft.prepareSave(desc: initialCard.desc, list: .toDo, context: context)
        guard case .success(let updatedDesc) = prepared else {
            Issue.record("Expected prepareSave to succeed")
            return
        }

        let saveReply = try route(router, CherryWriter().edit(card: "CF-2", desc: updatedDesc))
        #expect(saveReply.status == 200)

        // Re-read the board from SQLite (simulating closing & reopening the card) and confirm saved values appear.
        let reopenedLists = try decodeLists(store.lists(shown: true))
        let reopenedCard = try #require(reopenedLists.flatMap(\.cards).first { $0.id == "CF-2" })
        let reopenedDraft = CardRelationsDraft(desc: reopenedCard.desc)
        #expect(reopenedDraft.repos == ["acme/web", "acme/api"])
        #expect(reopenedDraft.dependencies == ["CF-1"])
        #expect(reopenedCard.desc.contains("Path: src/web"))

        let snapshot = buildSnapshot(trello: reopenedLists, dispatcher: DispatcherData(), t3: nil, now: relationsNoon)
        let task = try #require(snapshot.tasks.first { $0.id == "CF-2" })
        #expect(task.cardRepo == "acme/web")
        #expect(task.cardRepos == ["acme/web", "acme/api"])
        #expect(task.dependsOn == ["CF-1"])

        // Now remove acme/web and CF-1, save again, and verify persistence on reopen.
        var editAgain = reopenedDraft
        editAgain.removeRepo("acme/web")
        editAgain.removeDependency("CF-1")
        let secondContext = CardDependencyContext(cardID: "CF-2", cardShortLink: "CF-2", lists: reopenedLists)
        let secondPrepared = editAgain.prepareSave(desc: reopenedCard.desc, list: .toDo, context: secondContext)
        guard case .success(let secondDesc) = secondPrepared else {
            Issue.record("Expected second prepareSave to succeed")
            return
        }
        let secondReply = try route(router, CherryWriter().edit(card: "CF-2", desc: secondDesc))
        #expect(secondReply.status == 200)

        let finalLists = try decodeLists(store.lists(shown: true))
        let finalCard = try #require(finalLists.flatMap(\.cards).first { $0.id == "CF-2" })
        let finalDraft = CardRelationsDraft(desc: finalCard.desc)
        #expect(finalDraft.repos == ["acme/api"])
        #expect(finalDraft.dependencies == [])
        #expect(finalCard.desc.contains("Depends on: none"))
    }

    @Test("AC4 failed CherryAgent save (404 missing card) reports error and preserves pending draft changes")
    func failedSavePreservesDraft() throws {
        let store = try Store(path: ":memory:", now: RelationsClock().tick)
        _ = try store.importBoard(Data("""
        {"id":"b1","lists":[{"id":"l-todo","name":"To Do","pos":1}],
         "cards":[
          {"id":"\(relationsTID(60, "aaaaaaaaaaaaaaaa"))","shortLink":"Aaaa1111","name":"[Shop] First","desc":"Repo: acme/web\\nDepends on: none","idList":"l-todo","pos":1}]}
        """.utf8), actions: Data("[]".utf8))
        let router = Router(store: store, dispatcher: { nil })
        let lists = try decodeLists(store.lists(shown: true))
        let context = CardDependencyContext(cardID: "CF-99", cardShortLink: "CF-99", lists: lists)

        var draft = CardRelationsDraft(desc: "Repo: acme/web\nDepends on: none")
        let ok3 = draft.addRepo("acme/api")
        #expect(ok3)
        let ok4 = draft.addDependency("CF-1", context: context)
        #expect(ok4)

        let prepared = draft.prepareSave(desc: "Repo: acme/web\nDepends on: none", list: .toDo, context: context)
        guard case .success(let updatedDesc) = prepared else {
            Issue.record("Expected prepareSave to succeed")
            return
        }
        let reply = try route(router, CherryWriter().edit(card: "CF-99", desc: updatedDesc))
        #expect(reply.status == 404)
        draft.recordSaveFailure("HTTP \(reply.status)")
        #expect(draft.saveError == "HTTP 404")
        #expect(draft.repos == ["acme/web", "acme/api"])
        #expect(draft.dependencies == ["CF-1"])
    }
}
