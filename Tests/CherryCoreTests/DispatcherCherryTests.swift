import Foundation
import Testing
@testable import CherryCore

// CF-374: the Node dispatcher's cherry.test.mjs. Node chose its store at startup (Trello, or CherryAgent over a socket) and
// tested the socket adapter. The Swift engine has one store, the DispatcherBoard port: these ports check that config no longer
// picks a store, that the engine drives the board through the same eight calls, and that a failing board is logged, not hidden.

/// A board where every call fails, as an unreachable store would.
struct BrokenBoard: DispatcherBoard {
    let error = FakeError(message: "CherryAgent GET /cards/CF-99 -> HTTP 404 There is no card CF-99.")
    func openCards() async throws -> [BoardCard] { throw error }
    func card(_ id: String) async throws -> BoardCard? { throw error }
    func move(_ id: String, to list: ListKind) async throws { throw error }
    func setDesc(_ id: String, _ desc: String) async throws { throw error }
    func comment(_ id: String, _ text: String) async throws { throw error }
    func comments(_ id: String) async throws -> [CardComment] { throw error }
    func createCard(title: String, desc: String, list: ListKind) async throws -> BoardCard? { throw error }
    func label(_ id: String, _ label: String) async throws { throw error }
}

@Suite struct DispatcherCherryTests {
    @Test("N cherry.test.mjs depsOf reads CF ids beside Trello short links")
    func depsOfReadsCFIds() {
        #expect(DispatcherCore.depsOf("Depends on: D1 aB3dE5fG merged; D2 CF-201 merged") == ["aB3dE5fG", "CF-201"])
        #expect(DispatcherCore.depsOf("Depends on: none") == [])
        #expect(DispatcherCore.depsOf("Depends on: D1 CF-7 merged, D2 CF-7 merged") == ["CF-7"])
    }

    @Test("N cherry.test.mjs storeKind is trello unless config says cherry")
    func noStoreKind() throws {
        // Swift has no store choice: `store` is a retired key, logged and ignored, whatever kind it names.
        for store in [#"{"kind":"trello"}"#, #"{"kind":"cherry","socket":"/x.sock"}"#, #"{"kind":"cherry"}"#, #"{"kind":"jira"}"#] {
            var lines: [String] = []
            let loaded = DispatcherConfig.load(Data(#"{"mode":"live","store":\#(store)}"#.utf8)) { lines.append($0) }
            #expect((try? loaded.get())?.mode == .live)
            #expect(lines == ["dispatcher.json: ignored retired keys store"])
        }
        var lines: [String] = []
        _ = DispatcherConfig.load(Data(#"{"mode":"live"}"#.utf8)) { lines.append($0) }
        #expect(lines.isEmpty)
    }

    @Test("N cherry.test.mjs cherryApi makes the same eight calls on the socket, as the dispatcher")
    func eightBoardCalls() async throws {
        let dep = BoardCard(id: "CF-201", list: .done, title: "dependency")
        let groomed = BoardCard(id: "CF-1", list: .toDo, title: "[Alpha] One",
                                desc: "Repo: acme/pilot · Path: src\nDepends on: D1 CF-201 merged\nNeeds access: Keychain `router-hml`\n- [NEEDS CLARIFICATION: worker — none assigned]")
        var w = try FlowWorld([dep, groomed, pilot("CF-2"), pilot("CF-3")])
        w.access.missing = [.keychain("router-hml", account: nil)]
        await w.tick()
        w.reply("T1", "RESULT: BLOCKED ci-flaky: timeout")
        w.reply("T2", "RESULT: PR \(pilotPR)")
        await w.tick(); await w.tick()
        let names = Set(w.board.calls.map { String($0.prefix { $0 != " " }) })
        #expect(names == ["openCards", "card", "move", "setDesc", "comment", "comments", "createCard", "label"])
        #expect(w.board.calls.contains("card CF-201"))
        #expect(w.board.calls.contains("move CF-2 | Building"))
        #expect(w.board.calls.contains("setDesc CF-1 | Repo: acme/pilot · Path: src\nDepends on: D1 CF-201 merged\nNeeds access: Keychain `router-hml`\n- Resolved: the dispatcher assigns the builder."))
        #expect(w.board.calls.contains("comments CF-3"))
        #expect(w.board.calls.contains { $0.hasPrefix("createCard Dispatcher: access needed | ") && $0.contains(" | Needs you | -> CF-") })
        #expect(w.board.calls.contains("label CF-2 | blocked:ci-flaky"))
        for line in w.board.calls where line.hasPrefix("comment ") {
            #expect(line.contains(" | Dispatcher | "), "\(line)")
        }
    }

    @Test("N cherry.test.mjs cherryApi fails loudly, like the Trello adapter")
    func brokenBoardIsLogged() async throws {
        let clock = FixedClock(flowStart), sink = EventSink(), store = FakeStateStore(), t3 = FakeT3()
        var engine = try DispatcherEngine(board: BrokenBoard(), t3: t3, gh: FakeGitHub(), access: FakeAccess(), config: flowConfig(), state: store,
                                          prompts: DispatcherPromptBook(), clock: clock, log: { sink.add($0) })
        await engine.tick()
        let errors = sink.events.compactMap(\.error)
        #expect(errors.count == 1)
        #expect(errors.first?.hasPrefix("tick: ") == true)
        #expect(errors.first?.contains("HTTP 404 There is no card CF-99.") == true)
        #expect(t3.calls.isEmpty)
        #expect(engine.state.cards.isEmpty)
    }
}
