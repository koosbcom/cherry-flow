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

        let snapshot = buildSnapshot(boardLists: reopenedLists, dispatcher: DispatcherData(), t3: nil, now: relationsNoon)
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

    @Test("F4 conditional PUT rejects concurrent description or list changes with HTTP 409 without overwriting")
    func conditionalPutRejectsConcurrentChange() throws {
        let store = try Store(path: ":memory:", now: RelationsClock().tick)
        _ = try store.importBoard(Data("""
        {"id":"b1","lists":[{"id":"l-backlog","name":"Backlog","pos":1},{"id":"l-todo","name":"To Do","pos":2}],
         "cards":[
          {"id":"\(relationsTID(60, "aaaaaaaaaaaaaaaa"))","shortLink":"Aaaa1111","name":"[Shop] Web","desc":"Repo: sample/web\\nDepends on: none","idList":"l-todo","pos":1}]}
        """.utf8), actions: Data("[]".utf8))
        let router = Router(store: store, dispatcher: { nil })

        let initial = try decodeLists(store.lists(shown: true)).flatMap(\.cards).first { $0.id == "CF-1" }!
        let concurrentDesc = "Repo: sample/web\nRepos: sample/web, sample/worker\nDepends on: none"
        let first = try route(router, CherryWriter().edit(card: "CF-1", desc: concurrentDesc, ifList: "l-todo", ifDesc: initial.desc))
        #expect(first.status == 200)

        // A stale write conditioned on the old description must fail with 409 and leave concurrentDesc intact.
        let staleDescWrite = try route(router, CherryWriter().edit(card: "CF-1", desc: "Repo: sample/web\nRepos: sample/web, sample/api\nDepends on: none", ifList: "l-todo", ifDesc: initial.desc))
        #expect(staleDescWrite.status == 409)
        let afterStale = try decodeLists(store.lists(shown: true)).flatMap(\.cards).first { $0.id == "CF-1" }!
        #expect(afterStale.desc == concurrentDesc)

        // A write conditioned on the wrong list must also fail with 409.
        let staleListWrite = try route(router, CherryWriter().edit(card: "CF-1", desc: "Repo: sample/api\nDepends on: none", ifList: "l-backlog", ifDesc: concurrentDesc))
        #expect(staleListWrite.status == 409)
        let afterListStale = try decodeLists(store.lists(shown: true)).flatMap(\.cards).first { $0.id == "CF-1" }!
        #expect(afterListStale.desc == concurrentDesc)
    }

    @Test("F7 & F8 CherryAgent GET /1/cards/<id> resolves archived cards and enforces case-sensitive short links")
    func agentResolvesArchivedCardsAndCaseSensitiveShortLinks() throws {
        let store = try Store(path: ":memory:", now: RelationsClock().tick)
        _ = try store.importBoard(Data("""
        {"id":"b1","lists":[{"id":"l-todo","name":"To Do","pos":1}],
         "cards":[
          {"id":"\(relationsTID(90, "aaaaaaaaaaaaaaaa"))","shortLink":"aBcD1234","name":"[Shop] Archived prereq","desc":"Repo: sample/web\\nDepends on: none","idList":"l-todo","pos":1,"closed":true},
          {"id":"\(relationsTID(60, "bbbbbbbbbbbbbbbb"))","shortLink":"xYzW5678","name":"[Shop] Open card","desc":"Repo: sample/web\\nDepends on: none","idList":"l-todo","pos":2}]}
        """.utf8), actions: Data("[]".utf8))
        let router = Router(store: store, dispatcher: { nil })

        // CF-1 is absent from open lists.
        let openLists = try decodeLists(store.lists(shown: true))
        #expect(openLists.flatMap(\.cards).map(\.id) == ["CF-2"])

        // Exact-case shortLink resolves the archived card via GET /1/cards/<id>, while wrong case returns 404.
        let exactReply = try route(router, CherryWriter().card("aBcD1234"))
        #expect(exactReply.status == 200)
        let info = try JSONDecoder().decode(ResolvedCardInfo.self, from: exactReply.body)
        #expect(info.id == "CF-1")
        #expect(info.shortLink == "aBcD1234")
        #expect(info.closed == true)
        #expect(info.idBoard == "b1")

        let wrongCaseReply = try route(router, CherryWriter().card("AbCd1234"))
        #expect(wrongCaseReply.status == 404)

        // Using the resolved archived card info allows validating and saving the dependency on CF-2.
        let context = CardDependencyContext(cardID: "CF-2", cardShortLink: "xYzW5678", lists: openLists, resolvedCards: [info])
        var draft = CardRelationsDraft(desc: "Repo: sample/web\nDepends on: none")
        let ok_1 = draft.addDependency("aBcD1234", context: context)
        #expect(ok_1)
        let prepared = draft.prepareSave(desc: "Repo: sample/web\nDepends on: none", list: .toDo, context: context)
        guard case .success(let updatedDesc) = prepared else {
            Issue.record("Expected saving archived dependency via resolved CherryAgent info to succeed")
            return
        }
        let saveReply = try route(router, CherryWriter().edit(card: "CF-2", desc: updatedDesc, ifList: "l-todo", ifDesc: "Repo: sample/web\nDepends on: none"))
        #expect(saveReply.status == 200)
        let reopened = try decodeLists(store.lists(shown: true)).flatMap(\.cards).first { $0.id == "CF-2" }!
        #expect(cardDependencies(reopened.desc) == ["CF-1"])
    }

    @Test("F11 GET /1/cards/<id> returns archived card desc so saving a cycle back to an open card is rejected")
    func agentArchivedCardLookupPreventsCycle() throws {
        let store = try Store(path: ":memory:", now: RelationsClock().tick)
        _ = try store.importBoard(Data("""
        {"id":"b1","lists":[{"id":"l-todo","name":"To Do","pos":1}],
         "cards":[
          {"id":"\(relationsTID(90, "aaaaaaaaaaaaaaaa"))","shortLink":"aBcD1234","name":"[Shop] Archived card","desc":"Repo: sample/web\\nDepends on: D1 CF-2","idList":"l-todo","pos":1,"closed":true},
          {"id":"\(relationsTID(60, "bbbbbbbbbbbbbbbb"))","shortLink":"xYzW5678","name":"[Shop] Open card","desc":"Repo: sample/web\\nDepends on: none","idList":"l-todo","pos":2}]}
        """.utf8), actions: Data("[]".utf8))
        let router = Router(store: store, dispatcher: { nil })

        let openLists = try decodeLists(store.lists(shown: true))
        let reply = try route(router, CherryWriter().card("CF-1"))
        #expect(reply.status == 200)
        let info = try JSONDecoder().decode(ResolvedCardInfo.self, from: reply.body)
        #expect(info.dependencies == ["CF-2"])

        let context = CardDependencyContext(cardID: "CF-2", cardShortLink: "xYzW5678", lists: openLists, resolvedCards: [info])
        #expect(context.wouldCycle(adding: "CF-1"))
        var draft = CardRelationsDraft(desc: "Repo: sample/web\nDepends on: none")
        draft.dependencyInput = "CF-1"
        let prepared = draft.prepareSave(desc: "Repo: sample/web\nDepends on: none", list: .toDo, context: context, reconcile: true)
        if case .failure(.validation) = prepared {
            // Rejected as cycle before any PUT is issued.
        } else {
            Issue.record("Expected archived cycle CF-2 -> CF-1 -> CF-2 to be rejected, got \(prepared)")
        }
    }

    @Test("F11 transitive mixed open/archived cycles are rejected before PUT")
    func mixedOpenArchivedCyclesRejectedBeforePut() async throws {
        // Graph in SQLite:
        // CF-1 (archived) -> CF-2 (open) -> CF-3 (archived) -> CF-4 (open)
        let store = try Store(path: ":memory:", now: RelationsClock().tick)
        _ = try store.importBoard(Data("""
        {"id":"b1","lists":[{"id":"l-todo","name":"To Do","pos":1}],
         "cards":[
          {"id":"\(relationsTID(120, "1111111111111111"))","shortLink":"Arch1111","name":"[Shop] Archived CF-1","desc":"Repo: sample/web\\nDepends on: D1 Open2222","idList":"l-todo","pos":1,"closed":true},
          {"id":"\(relationsTID(100, "2222222222222222"))","shortLink":"Open2222","name":"[Shop] Open CF-2","desc":"Repo: sample/web\\nDepends on: D1 Arch3333","idList":"l-todo","pos":2},
          {"id":"\(relationsTID(80, "3333333333333333"))","shortLink":"Arch3333","name":"[Shop] Archived CF-3","desc":"Repo: sample/web\\nDepends on: D1 CF-4","idList":"l-todo","pos":3,"closed":true},
          {"id":"\(relationsTID(60, "4444444444444444"))","shortLink":"Open4444","name":"[Shop] Open CF-4","desc":"Repo: sample/web\\nDepends on: none","idList":"l-todo","pos":4}]}
        """.utf8), actions: Data("[]".utf8))
        let router = Router(store: store, dispatcher: { nil })
        let openLists = try decodeLists(store.lists(shown: true))
        #expect(openLists.flatMap(\.cards).map(\.id) == ["CF-2", "CF-4"])

        // Include archived CF-3 in dispatcher.cards to verify traversal still fetches its desc even though it is "known".
        var dispatcher = DispatcherData()
        dispatcher.cards["CF-3"] = CardState(shortLink: "Arch3333", phase: .done)
        let cf4InitialDesc = "Repo: sample/web\nDepends on: none"
        let preliminary = CardDependencyContext(cardID: "CF-4", cardShortLink: "Open4444", lists: openLists, dispatcher: dispatcher)

        // Scenario A: CF-4 adds archived CF-1 -> CF-1 (archived) -> CF-2 (open) -> CF-3 (archived) -> CF-4 (open)
        var draftA = CardRelationsDraft(desc: cf4InitialDesc)
        draftA.dependencyInput = "CF-1"
        let seedsA = cardDependencyTraversalSeeds(draft: draftA, freshDesc: cf4InitialDesc, context: preliminary)
        #expect(seedsA == ["CF-1"])
        var fetchedA: [String] = []
        let resolvedA = await resolveTransitiveCardDependencies(seeds: seedsA, lists: openLists) { key in
            fetchedA.append(key)
            guard let reply = try? route(router, CherryWriter().card(key)), reply.status == 200 else { return nil }
            return try? JSONDecoder().decode(ResolvedCardInfo.self, from: reply.body)
        }
        #expect(fetchedA == ["CF-1", "Arch3333"])
        let contextA = CardDependencyContext(cardID: "CF-4", cardShortLink: "Open4444", lists: openLists, dispatcher: dispatcher, resolvedCards: resolvedA)
        let preparedA = draftA.prepareSave(desc: cf4InitialDesc, list: .toDo, context: contextA, reconcile: true)
        if case .failure(.validation) = preparedA {
            // Rejected before any PUT.
        } else {
            Issue.record("Expected CF-4 -> CF-1 -> CF-2 -> CF-3 -> CF-4 cycle to be rejected, got \(preparedA)")
        }

        // Scenario B: CF-4 adds open CF-2 -> CF-4 -> CF-2 (open) -> CF-3 (archived) -> CF-4
        var draftB = CardRelationsDraft(desc: cf4InitialDesc)
        let addedOpen = draftB.addDependency("CF-2", context: preliminary)
        #expect(addedOpen)
        let seedsB = cardDependencyTraversalSeeds(draft: draftB, freshDesc: cf4InitialDesc, context: preliminary)
        #expect(seedsB == ["CF-2"])
        var fetchedB: [String] = []
        let resolvedB = await resolveTransitiveCardDependencies(seeds: seedsB, lists: openLists) { key in
            fetchedB.append(key)
            guard let reply = try? route(router, CherryWriter().card(key)), reply.status == 200 else { return nil }
            return try? JSONDecoder().decode(ResolvedCardInfo.self, from: reply.body)
        }
        // Open CF-2 is traversed without a fetch; archived CF-3 is fetched even though it is in dispatcher.cards.
        #expect(fetchedB == ["Arch3333"])
        let contextB = CardDependencyContext(cardID: "CF-4", cardShortLink: "Open4444", lists: openLists, dispatcher: dispatcher, resolvedCards: resolvedB)
        let preparedB = draftB.prepareSave(desc: cf4InitialDesc, list: .toDo, context: contextB, reconcile: true)
        if case .failure(.validation) = preparedB {
            // Rejected before any PUT.
        } else {
            Issue.record("Expected CF-4 -> CF-2 -> CF-3 -> CF-4 cycle to be rejected, got \(preparedB)")
        }

        // CF-4 remains untouched in SQLite because neither cyclic edit reached PUT.
        let storedCF4 = try decodeLists(store.lists(shown: true)).flatMap(\.cards).first { $0.id == "CF-4" }
        #expect(storedCF4?.desc == cf4InitialDesc)
    }
}
