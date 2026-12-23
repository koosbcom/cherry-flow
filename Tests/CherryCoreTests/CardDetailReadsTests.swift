import Foundation
import Testing
@testable import CherryCore

@Suite @MainActor struct CardDetailReadsTests {
    private let reads = CardDetailReads()

    private func key(_ id: String, folder: String = "/invented/board") -> CardRelationsDraftKey {
        let store = CardStore.cherry(socket: "/invented/socket")
        return CardRelationsDraftKey(
            origin: CardRelationsOrigin(folder: folder, store: store, trelloStore: store, boardID: "board", canonicalBoardID: "board", sample: false),
            cardID: id
        )
    }

    private func reply(_ text: String, id: String? = nil) -> TrelloComment {
        TrelloComment(at: noon, text: text, id: id)
    }

    @Test("CF-512 duplicate readers issue one request and both callbacks see the publication")
    func duplicateReaders() async throws {
        let source = ControlledComments()
        let key = key("a")
        var published: [TrelloComment]?
        var callbackResults: [Bool] = []
        let first = try #require(reads.request(key, after: { callbackResults.append($0 && published != nil) }, load: source.load) {
            published = $0
            return $0 != nil
        })
        await source.waitForRequest()
        let duplicate = reads.request(key, after: { callbackResults.append($0 && published != nil) }, load: source.load) { _ in
            Issue.record("The duplicate must not publish")
            return false
        }
        #expect(duplicate == nil)
        #expect(published == nil)
        source.finish([])
        await first.value
        #expect(published == [])
        #expect(callbackResults == [true, true])
    }

    @Test("CF-512 reopening A after B prevents the oldest A from overwriting it")
    func reopensOutOfOrder() async throws {
        let first = ControlledComments(), second = ControlledComments(), third = ControlledComments()
        let a = key("a"), b = key("b")
        var published: [String: [TrelloComment]] = [:]
        var callbackResults: [Bool] = []
        let oldA = try #require(reads.request(a, after: { callbackResults.append($0) }, load: first.load) {
            published[a.cardID] = $0
            return $0 != nil
        })
        await first.waitForRequest()
        let readB = try #require(reads.request(b, reopening: true, load: second.load) {
            published[b.cardID] = $0
            return $0 != nil
        })
        await second.waitForRequest()
        let newA = try #require(reads.request(a, reopening: true, load: third.load) {
            published[a.cardID] = $0
            return $0 != nil
        })
        await third.waitForRequest()
        third.finish([reply("new A")])
        await newA.value
        second.finish([reply("only B")])
        await readB.value
        first.finish([reply("old A")])
        await oldA.value
        #expect(published == ["a": [reply("new A")], "b": [reply("only B")]])
        #expect(callbackResults == [true])
    }

    @Test("CF-512 a failed read is distinct from an empty list and can recover")
    func failureThenRecovery() async throws {
        let failed = ControlledComments(), recovered = ControlledComments()
        let key = key("a")
        var results: [[TrelloComment]?] = []
        var callbacks: [Bool] = []
        func publish(_ found: [TrelloComment]?) -> Bool {
            results.append(found)
            return found != nil
        }
        let firstTask = reads.request(key, after: { callbacks.append($0) }, load: failed.load, publish: publish)
        let first = try #require(firstTask)
        await failed.waitForRequest()
        failed.finish(nil)
        await first.value
        let retryTask = reads.request(key, after: { callbacks.append($0) }, load: recovered.load, publish: publish)
        let retry = try #require(retryTask)
        await recovered.waitForRequest()
        recovered.finish([])
        await retry.value
        #expect(results == [nil, []])
        #expect(callbacks == [false, true])
    }

    @Test("CF-512 switching origin and returning cannot revive an earlier response")
    func originRoundTrip() async throws {
        let old = ControlledComments(), other = ControlledComments(), current = ControlledComments()
        let a = key("a"), otherA = key("a", folder: "/invented/other")
        var callbacks: [Bool] = []
        func unexpected(_ found: [TrelloComment]?) -> Bool {
            Issue.record("Old origin published: \(String(describing: found))")
            return false
        }
        let firstTask = reads.request(a, after: { callbacks.append($0) }, load: old.load, publish: unexpected)
        let first = try #require(firstTask)
        await old.waitForRequest()
        reads.reset()
        let switchedTask = reads.request(otherA, load: other.load, publish: unexpected)
        let switched = try #require(switchedTask)
        await other.waitForRequest()
        reads.reset()
        var published: [TrelloComment]?
        let returned = try #require(reads.request(a, load: current.load) {
            published = $0
            return $0 != nil
        })
        await current.waitForRequest()
        old.finish([reply("old board")])
        other.finish([reply("other board")])
        current.finish([reply("current board")])
        await first.value
        await switched.value
        await returned.value
        #expect(published == [reply("current board")])
        #expect(callbacks == [false])
    }

    @Test("CF-512 a comment confirmed during the read stays visible without a duplicate")
    func keepsRecentlyPostedComments() async throws {
        let source = ControlledComments(), key = key("a")
        let missing = reply("posted after the snapshot", id: "c2")
        let present = reply("already there", id: "c1")
        var published: [TrelloComment]?
        let read = try #require(reads.request(key, load: source.load) {
            published = $0
            return $0 != nil
        })
        await source.waitForRequest()
        reads.notePosted(present, for: key)
        reads.notePosted(missing, for: key)
        source.finish([present])
        await read.value
        #expect(published == [missing, present])
    }
}

@MainActor private final class ControlledComments {
    private var pending: CheckedContinuation<[TrelloComment]?, Never>?
    private var started: CheckedContinuation<Void, Never>?

    func load() async -> [TrelloComment]? {
        await withCheckedContinuation {
            pending = $0
            started?.resume()
            started = nil
        }
    }

    func waitForRequest() async {
        if pending == nil { await withCheckedContinuation { started = $0 } }
    }

    func finish(_ result: [TrelloComment]?) {
        pending?.resume(returning: result)
        pending = nil
    }
}
