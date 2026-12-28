import Foundation
import Testing
@testable import CherryCore

// CF-644: the Operator screen's model, read from the CF-639 fixture and the dispatcher's state. Every sample is invented.

private let runsFixture = packageRoot.appendingPathComponent("Tests/CherryCoreTests/Fixtures/operator/runs.jsonl")
private let dayAfter = operatorDate("2026-12-28T12:00:00Z")!

private func fixtureRuns() throws -> [OperatorRun] { parseOperatorRuns(try Data(contentsOf: runsFixture)) }

private func dispatcher(_ phases: [String: Phase]) -> DispatcherData {
    DispatcherData(cards: phases.mapValues { CardState(shortLink: "", phase: $0) })
}

/// The board every run in these tests came from, open with every card the tests name.
private let boardA = "5f00000000000000000000a1"
private let openBoard = OperatorBoard(id: boardA, cards: ["CF-9001", "CF-9002", "CF-7", "6f00aa"])

/// The fixture's runs, recorded on board A (the fixture predates the `board` key).
private func onBoardA(_ runs: [OperatorRun]) -> [OperatorRun] { runs.map { var r = $0; r.board = boardA; return r } }

private func run(_ id: String, _ card: String, _ at: Date, _ outcome: OperatorOutcome = .answered) -> OperatorRun {
    OperatorRun(id: id, card: card, project: "Storefront", board: boardA, at: at, question: "q \(id)", outcome: outcome)
}

@Suite struct OperatorScreenTests {
    @Test("S2 Operator screen lists runs with reason and evidence")
    func listsRuns() throws {
        let screen = operatorScreen(runs: try fixtureRuns(), dispatcher: dispatcher([:]), now: dayAfter)
        // The broken op-4 line is skipped; the rest is newest first.
        #expect(screen.rows.map(\.id) == ["op-5", "op-3", "op-2", "op-1"])
        #expect(screen.header == "Resolved in 14 days: 1 of 4 (25%)")
        #expect(screen.share == OperatorShare(answered: 1, received: 4))

        let answered = try #require(screen.rows.last)
        #expect(answered.card == "CF-9001" && answered.project == "Storefront")
        #expect(answered.question == "Use the existing retry helper or add a new one?")
        #expect(answered.result == "Answered")
        #expect(answered.reason == "The repo already has a retry helper with tests.")
        #expect(answered.evidence == ["Sources/Net/Retry.swift:12 retry(times:delay:)"])
        #expect(answered.replyTitle == "Answer" && answered.reply == "Use the existing retry helper.")

        let escalated = screen.rows[2]
        #expect(escalated.result == "Brought to you" && escalated.reason == "Pricing is the owner's.")
        #expect(escalated.replyTitle == "Recommendation" && escalated.reply == "Charge by file; pages vary too much between customers.")
        #expect(escalated.options == ["Charge by file", "Charge by page"])
        #expect(escalated.evidence == ["Sources/Export/Exporter.swift:40 writes one file per order."])

        #expect(screen.rows[1].result == "Timed out" && screen.rows[1].reply == nil)
        #expect(screen.rows[0].result == "Failed" && screen.rows[0].reason == "Agent exited with code 1." && screen.rows[0].evidence.isEmpty)
    }

    @Test("Operator header: 7 of 9 rounds to 78 %, none in 14 days, and runs past 14 or 90 days")
    func header() {
        var runs = (0..<7).map { run("a\($0)", "CF-1", ago(Double($0) * 60)) }
        runs += (0..<2).map { run("e\($0)", "CF-1", ago(Double($0) * 60), .escalated) }
        runs.append(run("old", "CF-1", noon.addingTimeInterval(-20 * 86_400)))      // shown, not counted
        runs.append(run("gone", "CF-1", noon.addingTimeInterval(-91 * 86_400)))     // neither
        let screen = operatorScreen(runs: runs, dispatcher: nil, now: noon)
        #expect(screen.header == "Resolved in 14 days: 7 of 9 (78%)")
        #expect(screen.rows.count == 10 && screen.rows.last?.id == "old")

        let quiet = operatorScreen(runs: [run("old", "CF-1", noon.addingTimeInterval(-20 * 86_400))], dispatcher: nil, now: noon)
        #expect(quiet.header == "No questions in 14 days" && quiet.rows.count == 1)
        #expect(operatorScreen(runs: [], dispatcher: nil, now: noon).header == "No questions in 14 days")
    }

    @Test("S2 Change this while building sends an override")
    func changeWhileBuilding() throws {
        for phase in [Phase.building, .ci, .verifying] {
            let screen = operatorScreen(runs: [run("r", "CF-9001", ago(5))], dispatcher: dispatcher(["CF-9001": phase]), board: openBoard, now: noon)
            let row = try #require(screen.rows.first)
            #expect(row.changeThis == .available, "\(phase)")
            #expect(row.target == "CF-9001")
            #expect(operatorChange(row, text: "  Keep the old helper name.\n") == .success("override: Keep the old helper name."))
        }
        let row = try #require(operatorScreen(runs: [run("r", "CF-9001", ago(5))], dispatcher: dispatcher(["CF-9001": .building]), board: openBoard, now: noon).rows.first)
        // Typed with its own prefix: not doubled. Empty, or only the prefix: nothing to send.
        #expect(operatorChange(row, text: "override: use v2") == .success("override: use v2"))
        #expect(operatorChange(row, text: "   ") == .failure(OperatorChangeRefusal(reason: "Write what the builder should change.")))
        #expect(operatorChange(row, text: "Override:  ") == .failure(OperatorChangeRefusal(reason: "Write what the builder should change.")))
        // A text the dispatcher would read as an agent's signed message, and one too long for a comment.
        #expect(operatorChangeProblem("x | y") != nil)
        #expect(operatorChangeProblem(String(repeating: "a", count: 16_384)) != nil)
        #expect(operatorChangeProblem(String(repeating: "a", count: 16_000)) == nil)
    }

    @Test("Change this finds the dispatcher's key by short link")
    func changeByShortLink() throws {
        let data = DispatcherData(cards: ["6f00aa": CardState(shortLink: "CF-9001", phase: .building)])
        let row = try #require(operatorScreen(runs: [run("r", "CF-9001", ago(5))], dispatcher: data, board: openBoard, now: noon).rows.first)
        #expect(row.target == "6f00aa" && row.changeThis == .available)
    }

    @Test("S2 Change this after the builder finished is unavailable")
    func changeAfterDone() throws {
        let data = dispatcher(["CF-9001": .done])
        let row = try #require(operatorScreen(runs: [run("r", "CF-9001", ago(5))], dispatcher: data, now: noon).rows.first)
        let why = try #require(overrideProblem(card: "CF-9001", dispatcher: data))
        #expect(row.changeThis == .unavailable(why))
        #expect(operatorChange(row, text: "Keep the old name.") == .failure(OperatorChangeRefusal(reason: why)))

        // A card the dispatcher no longer follows, and unreadable dispatcher files: off too, each with its reason.
        let gone = try #require(operatorScreen(runs: [run("r", "CF-7", ago(5))], dispatcher: data, now: noon).rows.first)
        #expect(gone.changeThis == .unavailable(overrideProblem(card: "CF-7", dispatcher: data)!))
        let unread = try #require(operatorScreen(runs: [run("r", "CF-9001", ago(5))], dispatcher: nil, now: noon).rows.first)
        #expect(unread.changeThis == .unavailable("The dispatcher's files could not be read."))
    }

    @Test("S2 Operator screen in pt-BR and en")
    func bothLanguages() throws {
        let runs = onBoardA(try fixtureRuns()), data = dispatcher(["CF-9001": .building, "CF-9002": .done])
        let pt = try withCoreText(try catalogHook("pt-BR")) { operatorScreen(runs: runs, dispatcher: data, board: openBoard, now: dayAfter) }
        #expect(pt.header == "Resolvidas em 14 dias: 1 de 4 (25%)")
        #expect(pt.rows.map(\.result) == ["Falhou", "Vencida", "Trazida para você", "Respondida"])
        #expect(pt.rows[3].replyTitle == "Resposta" && pt.rows[2].replyTitle == "Recomendação")
        #expect(pt.rows[3].changeThis == .available)
        #expect(pt.rows[2].changeThis == .unavailable("O cartão não está com o builder nem nas verificações agora, então o dispatcher não o leria."))
        #expect(withCoreText(try catalogHook("pt-BR")) { operatorShareHeader(OperatorShare(answered: 0, received: 0)) } == "Nenhuma pergunta em 14 dias")
        #expect(withCoreText(try catalogHook("pt-BR")) { operatorChangeProblem("") } == "Escreva o que o builder deve mudar.")

        let en = try withCoreText(try catalogHook("en")) { operatorScreen(runs: runs, dispatcher: data, board: openBoard, now: dayAfter) }
        #expect(en == operatorScreen(runs: runs, dispatcher: data, board: openBoard, now: dayAfter))
        #expect(en.header == "Resolved in 14 days: 1 of 4 (25%)")
        #expect(en.rows.map(\.result) == ["Failed", "Timed out", "Brought to you", "Answered"])
        #expect(en.rows[2].changeThis == .unavailable("The card is not with the builder or the checks now, so the dispatcher would not read it."))
        // The run's own words (question, reason, evidence) are the dispatcher's and stay as written.
        #expect(pt.rows.map(\.question) == en.rows.map(\.question) && pt.rows.map(\.evidence) == en.rows.map(\.evidence))
    }

    @Test("Operator localization: every key of Operator.xcstrings has en and pt-BR, and every coreText key is in it")
    func everyKeyBothLanguages() throws {
        let url = packageRoot.appendingPathComponent("Sources/CherryFlow/Resources/Operator.xcstrings")
        let root = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let strings = try #require(root["strings"] as? [String: Any])
        #expect(strings.count > 10)
        for (key, entry) in strings {
            #expect(!(plainValue(entry, "en") ?? "").isEmpty, "\(key) has no en value")
            #expect(!(plainValue(entry, "pt-BR") ?? "").isEmpty, "\(key) has no pt-BR value")
        }
        #expect(catalogProblems(try Data(contentsOf: url)) == [])
        let text = try sourceLines("Sources/CherryCore/OperatorScreen.swift").joined(separator: "\n")
        let asked = text.matches(of: /coreText\(\s*"((?:[^"\\]|\\.)*)",\s*table: "Operator"/).map { String($0.1) }
        #expect(asked.count >= 10)
        #expect(asked.filter { strings[$0] == nil } == [])
        // The view's own literals: no English sentence untranslated, no literal without the bundle.
        let view = try sourceLines("Sources/CherryFlow/OperatorView.swift") + sourceLines("Sources/CherryFlow/AppModel+Operator.swift")
        #expect(unlocalizedLiterals(in: view) == [])
        #expect(untranslatedSentences(in: view, allow: "None") == [])
    }
}

// CF-644 review round 1: F1–F4.
@Suite struct OperatorScreenReviewTests {

    @Test("F2 a runs file that is missing is no runs; one that can't be reached is an error, not an empty history")
    func f2Unreadable() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cf-op-\(UUID().uuidString.prefix(8))")
        let folder = dir.appendingPathComponent("operator"), file = folder.appendingPathComponent("runs.jsonl")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
            try? FileManager.default.removeItem(at: dir)
        }
        #expect(readOperatorRunsFile(file, after: nil) == .missing)
        try Data("{}\n".utf8).write(to: file)
        guard case .read(let data, let stamp) = readOperatorRunsFile(file, after: nil) else { Issue.record("not read"); return }
        #expect(data == Data("{}\n".utf8))
        #expect(readOperatorRunsFile(file, after: stamp) == .unchanged)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: folder.path)
        guard getuid() != 0 else { return } // root reads through permissions
        guard case .unreadable(let why) = readOperatorRunsFile(file, after: stamp) else {
            Issue.record("an unreachable folder read as \(readOperatorRunsFile(file, after: stamp))"); return
        }
        #expect(why.hasPrefix("The runs file could not be read: "))
    }

    @Test("F3 a comment the store took is delivered even when the board changed meanwhile")
    func f3Delivered() {
        #expect(overrideDelivery(status: 200, sameBoard: true) == OverrideDelivery(delivered: true, updateBoard: true))
        #expect(overrideDelivery(status: 200, sameBoard: false) == OverrideDelivery(delivered: true, updateBoard: false))
        #expect(overrideDelivery(status: 500, sameBoard: false) == OverrideDelivery(delivered: false, updateBoard: false))
        #expect(overrideDelivery(status: nil, sameBoard: true) == OverrideDelivery(delivered: false, updateBoard: true))
    }

    @Test("F4 the length check reads the exact comment, a repeated override: prefix included")
    func f4ExactComment() {
        let body = String(repeating: "a", count: 16_384 - "override: ".count)
        #expect(operatorOverride(body).utf16.count == 16_384)
        #expect(operatorChangeProblem(body) == nil)
        let twice = "override: override: " + String(repeating: "a", count: 16_370)
        #expect(operatorOverride(twice).utf16.count > 16_384)
        #expect(operatorChangeProblem(twice) != nil)
        #expect(operatorChangeProblem(body + "a") != nil)
    }

    @Test("F1 Change this only when the run's recorded board is the open board and the card is on it")
    func f1RecordedBoard() throws {
        let data = DispatcherData(cards: ["CF-9001": CardState(shortLink: "CF-9001", repo: "acme/web", phase: .building)])
        let elsewhere = coreText("This run's card is not on the board that is open now.", table: "Operator")
        func change(board recorded: String?, open: OperatorBoard?) throws -> OperatorChangeThis {
            let run = OperatorRun(id: "r", card: "CF-9001", project: "Storefront", repo: "acme/web", board: recorded, at: ago(5),
                                  question: "q", outcome: .answered)
            return try #require(operatorScreen(runs: [run], dispatcher: data, board: open, now: noon).rows.first).changeThis
        }
        let boardB = "5f00000000000000000000b2"
        // Same board: on.
        #expect(try change(board: boardA, open: OperatorBoard(id: boardA, cards: ["CF-9001"])) == .available)
        // Same CF number, project and repo, but the run came from another board: off.
        #expect(try change(board: boardA, open: OperatorBoard(id: boardB, cards: ["CF-9001"])) == .unavailable(elsewhere))
        // A run without the board key: off, whatever is open.
        #expect(try change(board: nil, open: OperatorBoard(id: boardA, cards: ["CF-9001"])) == .unavailable(elsewhere))
        // Same board, but the card is not on it, or no board is open yet: off.
        #expect(try change(board: boardA, open: OperatorBoard(id: boardA, cards: [])) == .unavailable(elsewhere))
        #expect(try change(board: boardA, open: nil) == .unavailable(elsewhere))
        // overrideProblem still comes first: a Done card on the same board is off with its reason.
        let done = DispatcherData(cards: ["CF-9001": CardState(shortLink: "CF-9001", phase: .done)])
        let row = try #require(operatorScreen(runs: [OperatorRun(id: "r", card: "CF-9001", project: "Storefront", board: boardA, at: ago(5), question: "q", outcome: .answered)],
                                              dispatcher: done, board: OperatorBoard(id: boardA, cards: ["CF-9001"]), now: noon).rows.first)
        #expect(row.changeThis == .unavailable(overrideProblem(card: "CF-9001", dispatcher: done)!))
    }

    @Test("F1 a board switch before sending posts nothing")
    func f1SwitchBeforePost() async throws {
        let data = DispatcherData(cards: ["CF-9001": CardState(shortLink: "CF-9001", phase: .building)])
        let run = OperatorRun(id: "r", card: "CF-9001", project: "Storefront", board: boardA, at: ago(5), question: "q", outcome: .answered)
        var open: OperatorBoard? = OperatorBoard(id: boardA, cards: ["CF-9001"])
        func model() -> OperatorScreenModel { operatorScreen(runs: [run], dispatcher: data, board: open, now: noon) }
        let shown = try #require(model().rows.first)
        #expect(shown.changeThis == .available && operatorChangeStillOn(shown, in: model()))

        // The same order as the app's sendOverride: access, then the check right before the POST, then the POST.
        var posted: [String] = []
        func send(access: () -> Void) {
            access()
            guard operatorChangeStillOn(shown, in: model()) else { return }
            posted.append("override: x")
        }
        send { open = OperatorBoard(id: "5f00000000000000000000b2", cards: ["CF-9001"]) } // switched while getting access
        #expect(posted.isEmpty)
        send { open = nil } // the new board not read yet
        #expect(posted.isEmpty)
        open = OperatorBoard(id: boardA, cards: ["CF-9001"])
        send {}
        #expect(posted == ["override: x"])
        // A row whose target changed meanwhile is not the one shown.
        var moved = shown; moved.target = "other"
        #expect(!operatorChangeStillOn(moved, in: model()))
    }

    @Test("F1 round 4: the open board is the lists read with its canonical id, from the store and folder the POST uses")
    func f1OpenBoardFromItsOwnRead() throws {
        func card(_ id: String, _ link: String) -> TrelloCard {
            TrelloCard(id: id, shortLink: link, name: "[Storefront] x", desc: "", labels: [], lastActivity: noon)
        }
        let lists = [TrelloList(name: "Building", cards: [card("CF-9001", "CF-9001"), card("6f00aa", "Ab12Cd34")])]
        let open = try #require(operatorOpenBoard(canonicalID: boardA, lists: lists, readFromActiveStore: true))
        #expect(open == OperatorBoard(id: boardA, cards: ["CF-9001", "6f00aa", "Ab12Cd34"]))
        // No canonical id yet, no lists yet, or lists read from another store or dispatcher folder: no open board.
        #expect(operatorOpenBoard(canonicalID: nil, lists: lists, readFromActiveStore: true) == nil)
        #expect(operatorOpenBoard(canonicalID: boardA, lists: nil, readFromActiveStore: true) == nil)
        #expect(operatorOpenBoard(canonicalID: boardA, lists: lists, readFromActiveStore: false) == nil)

        // A run recorded on board A, card CF-9001 building: on only with board A's own lists open.
        let data = DispatcherData(cards: ["CF-9001": CardState(shortLink: "CF-9001", phase: .building)])
        let run = OperatorRun(id: "r", card: "CF-9001", project: "Storefront", board: boardA, at: ago(5), question: "q", outcome: .answered)
        func change(_ board: OperatorBoard?) throws -> OperatorChangeThis {
            try #require(operatorScreen(runs: [run], dispatcher: data, board: board, now: noon).rows.first).changeThis
        }
        #expect(try change(open) == .available)
        // Board B's lists, also with a CF-9001: off.
        let boardB = operatorOpenBoard(canonicalID: "5f00000000000000000000b2", lists: lists, readFromActiveStore: true)
        #expect(try change(boardB) != .available)
    }
}
