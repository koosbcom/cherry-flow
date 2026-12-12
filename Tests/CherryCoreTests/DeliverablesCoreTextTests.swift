import Foundation
import Testing
@testable import CherryCore

// CF-220: the text Deliverables.swift builds for the Deliverables screen goes through coreText, table Deliverables.
// A hook that prefixes every value with "PT:" stands in for pt-BR; each shown string must start with it.
// Never CoreText.install: suites run in parallel, so the hook is scoped with withCoreText.

private func card(_ id: String, _ stage: CardStage) -> FeatureCard {
    FeatureCard(id: id, project: "Storefront", feature: "PI-33", seen: SeenCard(title: id, shortLink: id, stage: stage, started: stage != .resting))
}
private func seen(_ stage: CardStage) -> SeenCard { SeenCard(title: "Task", shortLink: "AAAA0001", stage: stage, started: true) }

@Suite struct DeliverablesCoreTextTests {
    static let pt: CoreTextHook = { key, table in table == "Deliverables" ? "PT:" + key : key }

    func translated(_ texts: [String], count: Int? = nil) {
        #expect(!texts.isEmpty)
        if let count { #expect(texts.count == count, "\(texts)") }
        for t in texts { #expect(t.hasPrefix("PT:"), "\(t)") }
    }

    @Test("CF-220 DeliverableStatus.shown: every status; rawValue stays English") func statuses() {
        let shown = withCoreText(Self.pt) { DeliverableStatus.allCases.map(\.shown) }
        translated(shown, count: DeliverableStatus.allCases.count)
        #expect(DeliverableStatus.allCases.map(\.shown) == DeliverableStatus.allCases.map(\.rawValue))
        #expect(withCoreText(Self.pt) { DeliverableStatus.ready.rawValue } == "Ready to try")
    }

    @Test("CF-220 shownStageLine: every stage, with and without an environment; stageLine stays English") func stageLines() {
        func waiting(_ kind: StageKind, _ env: String?) -> Deliverable {
            var d = Deliverable(project: "Storefront", feature: "PI-33", name: "Saved cart")
            d.stages = [Stage(kind: kind, environment: env, card: "S")]
            d.cards = ["S": seen(.needsYou)]
            return d
        }
        let all = [waiting(.local, nil), waiting(.dev, "staging"), waiting(.dev, nil), waiting(.prod, "live"), waiting(.prod, nil)]
        let lines = withCoreText(Self.pt) { all.compactMap(\.shownStageLine) }
        translated(lines, count: all.count)
        #expect(lines[1] == "PT:Ready on staging" && lines[3] == "PT:Ready in live")
        #expect(withCoreText(Self.pt) { all.compactMap(\.stageLine) } == ["Ready to try locally", "Ready on staging", "Ready on dev", "Ready in live", "Ready in production"])
        #expect(all.compactMap(\.shownStageLine) == all.compactMap(\.stageLine))
    }

    @Test("CF-220 hints: every message, English unchanged without a hook") func hints() throws {
        var texts: [String] = []
        var english: [String] = []
        func take(_ d: Deliverable) { texts += withCoreText(Self.pt) { d.hints }; english += d.hints }

        // Runs in a test place, nothing joined yet; skipped stages with and without a reason.
        var d = Deliverable(project: "Storefront", feature: "PI-33", name: "Saved cart")
        d.runsIn = .test("staging")
        take(d)
        d.stages = [Stage(kind: .dev, decided: .skipped, reason: "Nothing on staging uses it"), Stage(kind: .prod, decided: .skipped)]
        take(d)
        // No rollout chosen, in a test place and in production; a rollout that is not one of its cards.
        var r = Deliverable(project: "Storefront", feature: "PI-33", name: "Saved cart")
        r.cards = ["A": seen(.done)]
        r.runsIn = .test("staging")
        take(r)
        r.runsIn = nil
        take(r)
        r.rollout = "GONE"
        take(r)
        // Waiting for a fix card.
        var f = Deliverable(project: "Storefront", feature: "PI-33", name: "Saved cart", rollout: "A")
        f.cards = ["A": seen(.done)]
        f.complaint = Deliverable.Complaint(text: "The bar stops", cards: ["A"], fix: nil)
        take(f)

        // Cards that joined after it was ready, then after he accepted it: one and several.
        var book = DeliverableBook()
        var board = [card("R", .done)]
        _ = book.save(Deliverable(id: "d", project: "Storefront", feature: "PI-33", name: "Saved cart", rollout: "R"), board: board, dispatcher: DispatcherData())
        _ = book.look(board, dispatcher: DispatcherData())
        board.append(card("B", .moving)); _ = book.look(board, dispatcher: DispatcherData()); take(book.deliverables[0])
        board.append(card("C", .moving)); _ = book.look(board, dispatcher: DispatcherData()); take(book.deliverables[0])
        board = [card("R", .done), card("B", .done), card("C", .done)]; _ = book.look(board, dispatcher: DispatcherData())
        book.accept("d", now: noon)
        try #require(book.deliverables[0].status == .accepted)
        board.append(card("D", .moving)); _ = book.look(board, dispatcher: DispatcherData()); take(book.deliverables[0])
        board.append(card("E", .moving)); _ = book.look(board, dispatcher: DispatcherData()); take(book.deliverables[0])

        translated(texts)
        let expected = [
            "Runs in staging", "No card has the feature PI-33 yet",
            "Dev skipped: Nothing on staging uses it", "Prod skipped: not chosen",
            "Choose the staging rollout card, or it can never be ready",
            "Choose the production rollout card, or it can never be ready",
            "The rollout card was dropped or has another feature. Choose another one",
            "Waiting for a fix card with the feature PI-33",
            "1 new card since it was ready", "2 new cards since it was ready",
            "1 new card since you accepted it", "2 new cards since you accepted it",
        ]
        for e in expected { #expect(english.contains(e), "\(e) missing from \(english)") }
        #expect(texts.count == english.count)
    }

    @Test("CF-220 counts in hints follow the locale: 1.234 in pt-BR") func hintCounts() {
        var book = DeliverableBook()
        var board = [card("R", .done)]
        _ = book.save(Deliverable(id: "d", project: "Storefront", feature: "PI-33", name: "Saved cart", rollout: "R"), board: board, dispatcher: DispatcherData())
        _ = book.look(board, dispatcher: DispatcherData())
        board += (0..<1234).map { card("N\($0)", .moving) }
        _ = book.look(board, dispatcher: DispatcherData())
        let d = book.deliverables[0]
        #expect(d.hints(locale: Locale(identifier: "pt_BR")).contains("1.234 new cards since it was ready"))
        #expect(d.hints(locale: Locale(identifier: "en_US")).contains("1,234 new cards since it was ready"))
        #expect(withCoreText(Self.pt) { d.hints(locale: Locale(identifier: "pt_BR")) }.contains("PT:1.234 new cards since it was ready"))
    }

    @Test("CF-220 F7 plural forms follow the app's language, digits follow the user's locale", arguments: [1, 21, 1234])
    func pluralByLanguage(_ n: Int) {
        var book = DeliverableBook()
        var board = [card("R", .done)]
        _ = book.save(Deliverable(id: "d", project: "Storefront", feature: "PI-33", name: "Saved cart", rollout: "R"), board: board, dispatcher: DispatcherData())
        _ = book.look(board, dispatcher: DispatcherData())
        board += (0..<n).map { card("N\($0)", .moving) }
        _ = book.look(board, dispatcher: DispatcherData())
        let hints = book.deliverables[0].hints(locale: Locale(identifier: "ru_RU"), language: "en")
        let expected = [1: "1 new card since it was ready", 21: "21 new cards since it was ready",
                        1234: "1\u{00A0}234 new cards since it was ready"][n]!
        // Russian groups digits with a no-break space; accept the narrow one too, which newer ICU data uses.
        let found = hints.map { $0.replacingOccurrences(of: "\u{202F}", with: "\u{00A0}") }
        #expect(found.contains(expected), "\(hints)")
    }

    /// Deliverables.xcstrings compiled by `xcstringstool` (macOS only), so the hook returns the catalog's real plural formats.
    static func compiledCatalog() throws -> URL {
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("cf220-\(UUID().uuidString)")
        let tool = Process()
        tool.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        tool.arguments = ["xcstringstool", "compile", packageRoot.appendingPathComponent("Sources/CherryFlow/Resources/Deliverables.xcstrings").path,
                          "--output-directory", out.path]
        try tool.run(); tool.waitUntilExit()
        try #require(tool.terminationStatus == 0)
        return out
    }

    @Test("CF-220 F7 through the compiled catalog: plural by the app's language, digits by ru_RU",
          .enabled(if: FileManager.default.isExecutableFile(atPath: "/usr/bin/xcrun")))
    func pluralThroughCatalog() throws {
        let catalog = try Self.compiledCatalog()
        defer { try? FileManager.default.removeItem(at: catalog) }
        var book = DeliverableBook()
        var board = [card("R", .done)]
        _ = book.save(Deliverable(id: "d", project: "Storefront", feature: "PI-33", name: "Saved cart", rollout: "R"), board: board, dispatcher: DispatcherData())
        _ = book.look(board, dispatcher: DispatcherData())
        var shown: [Int: Deliverable] = [:]
        for n in [1, 21, 1234] {
            board = [card("R", .done)] + (0..<n).map { card("N\($0)", .moving) }
            _ = book.look(board, dispatcher: DispatcherData())
            shown[n] = book.deliverables[0]
        }
        let ru = Locale(identifier: "ru_RU")
        func hints(_ n: Int, _ language: String) throws -> [String] {
            let bundle = try #require(Bundle(path: catalog.appendingPathComponent("\(language).lproj").path))
            let hook: CoreTextHook = { key, table in bundle.localizedString(forKey: key, value: key, table: table) }
            return withCoreText(hook) { shown[n]!.hints(locale: ru, language: language) }
                .map { $0.replacingOccurrences(of: "\u{202F}", with: "\u{00A0}") }
        }
        // ru_RU puts 21 in its `one` category; pt-BR and English put it in `other`.
        #expect(try hints(1, "pt-BR").contains("1 cartão novo desde que ficou pronta"))
        #expect(try hints(21, "pt-BR").contains("21 cartões novos desde que ficou pronta"))
        #expect(try hints(1234, "pt-BR").contains("1\u{00A0}234 cartões novos desde que ficou pronta"))
        #expect(try hints(1, "en").contains("1 new card since it was ready"))
        #expect(try hints(21, "en").contains("21 new cards since it was ready"))
        #expect(try hints(1234, "en").contains("1\u{00A0}234 new cards since it was ready"))
    }

    @Test("CF-220 estimateLine: both variants, hours in the user's locale") func estimate() {
        var d = Deliverable(project: "Storefront", feature: "PI-33", name: "Saved cart", rollout: "id-B")
        d.cards = ["id-B": SeenCard(title: "B", shortLink: "BBBB0001", stage: .moving, started: true)]
        d.estimate = FeatureEstimate(total: Range85(p50: 6.5 * 3600, p85: 9 * 3600), agents: 3600, you: 3600, perCard: [:], criticalPath: [], sample: 3, lowConfidence: false)
        let start = noon.addingTimeInterval(-10 * 3600)
        let events = [PhaseEvent(at: start, card: "BBBB0001", to: .building)]
        let now = start.addingTimeInterval(7.25 * 3600)
        let pt = Locale(identifier: "pt_BR"), en = Locale(identifier: "en_US")
        let lines = withCoreText(Self.pt) { [d.estimateLine(now: now, events: [], locale: pt), d.estimateLine(now: now, events: events, locale: pt)].compactMap { $0 } }
        translated(lines, count: 2)
        #expect(lines == ["PT:estimated 6,5–9 h", "PT:estimated 6,5–9 h, now 7,3 h"])
        #expect(d.estimateLine(now: now, events: [], locale: en) == "estimated 6.5–9 h")
        #expect(d.estimateLine(now: now, events: events, locale: en) == "estimated 6.5–9 h, now 7.3 h")
    }
}
