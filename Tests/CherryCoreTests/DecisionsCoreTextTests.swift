import Foundation
import Testing
@testable import CherryCore
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// CF-221: the text CherryCore builds for the Decisions screen goes through coreText, table Decisions.
// A hook that prefixes every value with "PT:" stands in for pt-BR; each shown string must start with it,
// and every text a machine reads (replies to the dispatcher and the builder) must not.
// Never CoreText.install: suites run in parallel, so the hook is scoped with withCoreText.

private let asked = ago(30)
private let pr = URL(string: "https://github.com/acme/shop/pull/7")!

@Suite struct DecisionsCoreTextTests {
    static let pt: CoreTextHook = { key, table in table == "Decisions" ? "PT:" + key : key }

    func translated(_ texts: [String], _ where_: String = "") {
        #expect(!texts.isEmpty, "\(where_)")
        for t in texts { #expect(t.hasPrefix("PT:"), "\(where_): \(t)") }
    }

    // MARK: Decisions.swift

    @Test("CF-221 classify: every fixed question, label and detail is shown text; replies stay English") func classified() {
        let asks = [
            "approve to ship. All checks are green.",
            "Could not start the builder: the thread did not open",
            "The dispatcher stopped while starting the builder",
            "Verifier run failed: exit 1",
            "Builder is blocked (agent-error): the model stopped",
            "Still waiting after 2h for acme/shop#6",
            "No green required CI on abc1234",
            "these cards wait in To Do for access: a key",
            "Builder is blocked (access): needs the staging key",
            "Round 3: F1 fixed, F3 new (drift). Verifier failed it 3 times; the reviewer raised new ones.\nF3. `src/a.ts:1` new thing",
            "Round 3: F2, F3 new (drift). Verifier failed it 3 times; the reviewer raised new ones.\nF2. `src/a.ts:1` one\nF3. `src/b.ts:2` two",
            "Round 2: The builder disputes F1, F2 and pushed nothing",
            "Round 2: F1 open. Verifier failed it 2 times.\nF1. `src/a.ts:1` still broken",
            "Verifier failed it 3 times. Latest findings:\n1. broken",
        ]
        let decisions = withCoreText(Self.pt) { asks.map { classify(ask: $0, pr: pr) } }
        for (ask, d) in zip(asks, decisions) {
            translated([d.question], ask)
            let options = [d.recommended].compactMap { $0 } + d.alternatives
            translated(options.map(\.label) + options.map(\.detail), ask)
            for o in options { if case .copyAndOpen(let reply) = o.action { #expect(!reply.hasPrefix("PT:"), "\(ask): \(reply)") } }
        }
        #expect(Set(decisions.map(\.question)).count == 11) // every fixed question showed up
        #expect(decisions[9].recommended?.label == "PT:Move it to follow-ups")
        #expect(decisions[10].recommended?.label == "PT:Move them to follow-ups")
        #expect(decisions[10].recommended?.action == .copyAndOpen("drop F2, F3: they become follow-up tasks, and no review may fail because of them."))

        // An agent's own recommendation is its words; only the detail around it is the app's.
        let agent = withCoreText(Self.pt) { classify(ask: "Builder asks: per line or per invoice?\n**Recommendation:** per line", pr: nil) }
        #expect(agent.recommended?.label == "per line")
        translated([agent.recommended?.detail ?? ""], "agent")
        #expect(agent.recommended?.action == .copyAndOpen("per line"))
    }

    // MARK: Answering.swift

    @Test("CF-221 answerable: every reason nobody will read an answer") func unanswerable() {
        func state(_ phase: Phase, scoped: Bool = false, askAt: Date? = asked) -> CardState {
            CardState(shortLink: "AAAA1111", phase: phase, phaseAt: asked, askAt: askAt, scopedReview: scoped)
        }
        let cases: [(DispatcherData, [TrelloComment])] = [
            (DispatcherData(cards: ["x": state(.done)]), []),
            (DispatcherData(cards: ["x": state(.stopped)]), []),
            (DispatcherData(cards: ["x": state(.asking, scoped: true)]), []),
            (DispatcherData(cards: ["x": state(.approval)]), []),
            (DispatcherData(cards: ["x": state(.building)]), []),
            (DispatcherData(cards: [:]), []),
            (DispatcherData(cards: ["x": state(.asking)]), [TrelloComment(at: ago(5), text: "per line")]),
        ]
        let reasons = withCoreText(Self.pt) {
            cases.compactMap { d, c -> String? in if case .no(let why) = answerable(card: "x", dispatcher: d, comments: c) { why } else { nil } }
        }
        #expect(reasons.count == cases.count)
        #expect(Set(reasons).count == cases.count)
        translated(reasons, "answerable")
    }

    @Test("CF-221 answerProblem, answerReach and answerNotes") func answerChecks() {
        let plain = AnswerWindow(askAt: asked), starting = AnswerWindow(askAt: asked, resumeTo: "starting")
        let texts: [String?] = withCoreText(Self.pt) {
            [answerProblem("  ", plain), answerProblem(String(repeating: "x", count: 16_385), plain), answerProblem("go on", starting),
             answerProblem("Bot | hello", plain), answerProblem("override: keep it", plain),
             answerReach(AnswerWindow(askAt: asked, resumeTo: "ci")), answerReach(AnswerWindow(askAt: asked, resumeTo: "waiting")), answerReach(starting)]
            + answerNotes(String(repeating: "a ", count: 400), AnswerWindow(askAt: asked, questions: 3), kind: .question)
            + answerNotes("retry please", plain, kind: .question)
            + answerNotes(String(repeating: "a ", count: 400), plain, kind: .question)
        }
        #expect(texts.allSatisfy { $0 != nil })
        #expect(texts.count == 12)
        translated(texts.compactMap { $0 }, "answer checks")
        #expect(withCoreText(Self.pt) { answerReach(plain) } == nil)
    }

    @Test("CF-221 overrideProblem, afterQuitting and what a followed answer says") func followUps() {
        let window = AnswerWindow(askAt: asked, phaseAt: asked)
        let item = PendingAnswer(id: "x", title: "A task", text: "per line", typed: true, ask: TrelloComment(at: asked, text: "q"), sendAt: noon)
        var sending = item; sending.sending = true
        let texts: [String?] = withCoreText(Self.pt) {
            var waiting = FollowedAnswer(card: "x", window: window, title: "A task", at: ago(4))
            var lost = waiting, stopped = waiting
            return [overrideProblem(card: "x", dispatcher: DispatcherData(cards: [:])),
                    overrideProblem(card: "x", dispatcher: DispatcherData(cards: ["x": CardState(shortLink: "x", phase: .asking)])),
                    afterQuitting(item), afterQuitting(sending),
                    waiting.update(.waiting, now: noon), lost.update(.lost, now: noon), stopped.update(.stopped, now: noon)]
        }
        #expect(texts.allSatisfy { $0 != nil })
        translated(texts.compactMap { $0 }, "follow-ups")
        // The override itself is read by the dispatcher.
        #expect(withCoreText(Self.pt) { overrideAfter("keep it", typed: true, window: AnswerWindow(askAt: asked, resumeTo: "ci")) } == "override: keep it")
    }

    // MARK: AnswerSender.swift

    /// A Trello that answers every request from fixed values.
    struct Trello: Sendable {
        var card: Int? = 200, comments: Int? = 200, post: Int? = 200
        var list = "Needs Sergio", closed = false, askOnCard = true
        func answer(_ r: URLRequest) -> (status: Int?, data: Data) {
            if r.httpMethod == "POST" { return (post, Data("{}".utf8)) }
            if (r.url?.path ?? "").hasSuffix("/actions") {
                let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = TimeZone(identifier: "UTC"); f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss.SSS'Z'"
                let all = askOnCard ? [["date": f.string(from: asked), "data": ["text": "Dispatcher | Sergio ask: Builder asks: which one?"]] as [String: Any]] : []
                return (comments, try! JSONSerialization.data(withJSONObject: all))
            }
            return (card, try! JSONSerialization.data(withJSONObject: ["id": "x", "closed": closed, "list": ["name": list]] as [String: Any]))
        }
    }

    func send(_ t: Trello, text: String = "per line", state: CardState? = CardState(shortLink: "x", phase: .asking, phaseAt: asked, askAt: asked, resumeTo: "building")) async -> String? {
        let data = state.map { DispatcherData(cards: ["x": $0]) }
        let sender = AnswerSender(reader: TrelloReader(boardID: "b", key: "k", token: "t"), writer: TrelloWriter(key: "k", token: "t"),
                                  dispatcher: { data }, web: { t.answer($0) }, pause: { _ in })
        let answer = PendingAnswer(id: "x", title: "A task", text: text, typed: true, ask: TrelloComment(at: asked, text: "Builder asks: which one?"), sendAt: noon)
        switch await withCoreText(Self.pt, { await sender.send(answer) }) {
        case .sent: return nil
        case .notSent(let why), .unsure(let why): return why
        }
    }

    @Test("CF-221 AnswerSender: every reason an answer was not sent") func notSent() async {
        var unreadable = Trello(post: 500); unreadable.comments = 200
        var reasons: [String?] = [
            await send(Trello(card: 500)),
            await send(Trello(card: 429)),
            await send(Trello(closed: true)),
            await send(Trello(list: "Done")),
            await send(Trello(comments: 500)),
            await send(Trello(), state: nil),
            await send(Trello(), state: CardState(shortLink: "x", phase: .done)),
            await send(Trello(askOnCard: false)),
            await send(Trello(), text: "Bot | hello"),
            await send(Trello(post: 403)),
            await send(Trello(post: 500)),
        ]
        // No clear reply and the comments can't be read afterwards: unsure.
        reasons.append(await send(Trello(comments: 200, post: nil)))
        #expect(reasons.allSatisfy { $0 != nil })
        translated(reasons.compactMap { $0 }, "AnswerSender")
        #expect(reasons[0] == "PT:Trello did not show the card PT:(error 500).")
        #expect(withCoreText(Self.pt) { trelloBusy }.hasPrefix("PT:"))
    }

    // MARK: FailedReview.swift

    @Test("CF-221 failedReview: every problem, what came up before, the length warnings") func failedReviews() throws {
        func ask(_ text: String) -> TrelloComment { TrelloComment(at: ago(5), text: text) }
        let problems: [String?] = withCoreText(Self.pt) {
            [failedReview(ask: ask("Round 2: Verifier failed it 2 times.\nnothing numbered"), comments: [], full: nil)?.problem,
             failedReview(ask: ask("Verifier failed it 3 times. Latest findings:"), comments: [], full: nil)?.problem,
             failedReview(ask: ask("Verifier failed it 3 times. Latest findings:\n1. " + String(repeating: "x", count: 1_500)), comments: [], full: nil)?.problem,
             failedReview(ask: ask("Verifier failed it 3 times. Latest findings:"), comments: [], full: "")?.problem]
        }
        #expect(problems.allSatisfy { $0 != nil })
        translated(problems.compactMap { $0 }, "problems")

        func earlier(_ minutes: Double) -> TrelloComment { TrelloComment(at: ago(minutes), text: "Dispatcher | Verifier: FAIL (send-back 1)\n1. **AC3.** broken") }
        let latest = ask("Verifier failed it 3 times. Latest findings:\n1. **AC3.** still broken")
        let once = try #require(withCoreText(Self.pt) { failedReview(ask: latest, comments: [earlier(40)], full: nil) })
        let twice = try #require(withCoreText(Self.pt) { failedReview(ask: latest, comments: [earlier(40), earlier(20)], full: nil) })
        #expect(once.again[1] == "PT:AC3 also came up in 1 earlier reviews") // the stub hook has no plural forms
        #expect(twice.again[1] == "PT:AC3 also came up in 2 earlier reviews")

        let long = FailedReview(findings: [Finding(number: 1, text: String(repeating: "x ", count: 9_000), marks: [], file: nil)], failures: 3, again: [:], problem: nil)
        let many = FailedReview(findings: (1...12).map { Finding(number: $0, text: "Finding \($0) " + String(repeating: "about something long ", count: 6), marks: [], file: nil) },
                                failures: 3, again: [:], problem: nil)
        let warnings: [String] = withCoreText(Self.pt) {
            [long.replyProblem(fixing: [1], rest: .leaveOut)].compactMap { $0 } + many.notes(fixing: [1], rest: .leaveOut)
        }
        #expect(warnings.count == 2)
        translated(warnings, "warnings")
        // The reply goes to the builder: English.
        #expect(withCoreText(Self.pt) { many.reply(fixing: [1], rest: .newTask) }?.hasPrefix("Work one more round") == true)
    }

    // MARK: ReviewLoop.swift

    @Test("CF-221 ReviewLoop: summary and reading") func loops() {
        let one = ReviewLoop(reviews: 1, sameCommit: 0, asks: 1, repeated: true, ledger: [])
        let drift = ReviewLoop(reviews: 6, sameCommit: 3, asks: 2, repeated: false,
                               ledger: [LedgerFinding(id: "F1", text: "a", status: "fixed"), LedgerFinding(id: "F2", text: "b", status: "open")])
        let stuck = ReviewLoop(reviews: 4, sameCommit: 1, asks: 0, repeated: true, ledger: [])
        let (summaries, readings) = withCoreText(Self.pt) { ([one.summary, drift.summary, stuck.summary], [drift.reading, stuck.reading].compactMap { $0 }) }
        #expect(summaries == [
            "PT:1 reviews, PT:some findings came back, PT:1 asks to you.", // the stub hook has no plural forms
            "PT:6 reviews, PT:3 on the same commit, PT:no finding came back, PT:2 asks to you, PT:1 of 2 findings settled, 1 open.",
            "PT:4 reviews, PT:some findings came back.",
        ])
        #expect(readings.count == 2)
        translated(readings, "reading")
    }

    // MARK: DecisionTalk.swift

    @Test("CF-221 answerTarget for every asker") func targets() {
        let names = withCoreText(Self.pt) { Asker.allCases.map(answerTarget) }
        #expect(Set(names).count == Asker.allCases.count)
        translated(names, "answerTarget")
    }

    // MARK: The helper protocol stays English (F1–F3)

    @Test("CF-221 a brief written in English still matches and explains every choice after switching to pt-BR") func briefAcrossLanguages() throws {
        var english = classify(ask: "No green required CI on abc1234", pr: pr)
        var shown = withCoreText(Self.pt) { classify(ask: "No green required CI on abc1234", pr: pr) }
        english.answer = .yes(AnswerWindow(askAt: asked)); shown.answer = english.answer // replies are offered only while one is read
        // The prompt names the choices by the same English keys in both languages.
        #expect(optionLabels(english) == optionLabels(shown))
        #expect(optionLabels(shown).contains("Check again"))
        #expect(shown.recommended?.label == "PT:Check again" && shown.recommended?.key == "Check again")
        #expect(shown.alternatives.map(\.key) == english.alternatives.map(\.label))

        let reply = "Here it is.\n\(replyStart)\n" + #"{"context": "Lets gardeners set watering times", "problem": "The repo has no required check.", "ask": "Look at the checks again?", "options": [{"label": "Check again", "leadsTo": "The same question comes back."}, {"label": "Open the card", "leadsTo": "You read the card."}], "blocks": [{"type": "compare", "options": [{"name": "Check again", "leadsTo": "It asks again.", "good": ["quick"], "bad": ["loops"]}]}]}"# + "\n\(replyEnd)"
        let (brief, problems) = withCoreText(Self.pt) { parseBrief(reply, options: optionLabels(shown)) }
        #expect(problems == [])
        let b = try #require(brief)
        #expect(leadsTo(try #require(shown.recommended).key, in: b) == "The same question comes back.")
        #expect(leadsTo(DecisionOption.openCard.key, in: b) == "You read the card.")
        // On screen the brief's choices carry the pt-BR labels.
        let onScreen = withCoreText(Self.pt) { displayed(b, for: shown) }
        #expect(onScreen.options.map(\.label) == ["PT:Check again", "PT:Open the card"])
        if case .compare(let c)? = onScreen.blocks.first { #expect(c.map(\.name) == ["PT:Check again"]) } else { Issue.record("no compare block: \(onScreen.blocks)") }
    }

    @Test("CF-221 a brief's choice takes the label of the option the screen offers, not of a hidden one with the same key") func displayedOffered() {
        // Not offered: a reply is offered only while one is read, and this decision takes none.
        let hidden = DecisionOption(label: "PT:Check again (hidden)", detail: "", action: .copyAndOpen("Retry the checks."), key: "Check again")
        let visible = DecisionOption(label: "PT:Check again", detail: "", action: .openCard, key: "Check again")
        let d = Decision(kind: .other, recommended: hidden, alternatives: [visible])
        #expect(optionLabels(d) == ["Check again"])
        let brief = DecisionBrief(context: "c", problem: "p", ask: "a", options: [OptionNote(label: "Check again", leadsTo: "It asks again.")],
                                  blocks: [.compare([OptionCompare(name: "Check again", leadsTo: "x", good: [], bad: [])])])
        let shown = displayed(brief, for: d)
        #expect(shown.options.map(\.label) == ["PT:Check again"])
        if case .compare(let c)? = shown.blocks.first { #expect(c.map(\.name) == ["PT:Check again"]) } else { Issue.record("no compare block") }
    }

    @Test("CF-221 a preset caption belongs to the turn its button sent, and goes when that turn is rolled back") func presetTurns() {
        // The button sends turn 0; it shows under the caption, later typed turns as written.
        var m = PresetTurn.asking(nil, turn: 0, preset: 1)
        #expect(PresetTurn.shown(m, at: 0) == 1)
        m = PresetTurn.asking(m, turn: 1, preset: nil)
        #expect(PresetTurn.shown(m, at: 0) == 1 && PresetTurn.shown(m, at: 1) == nil)
        // Sending the preset failed: turn 0 is taken back with its marker, so the typed question that becomes turn 0 shows as written.
        var failed = PresetTurn.asking(nil, turn: 0, preset: 1)
        failed = PresetTurn.rolledBack(failed, turn: 0)
        failed = PresetTurn.asking(failed, turn: 0, preset: nil)
        #expect(failed == nil && PresetTurn.shown(failed, at: 0) == nil)
        // Typed text taking a turn a marker still names clears it; a typed turn that fails leaves another turn's marker alone.
        #expect(PresetTurn.asking(PresetTurn(turn: 0, preset: 2), turn: 0, preset: nil) == nil)
        #expect(PresetTurn.rolledBack(PresetTurn(turn: 0, preset: 2), turn: 1) == PresetTurn(turn: 0, preset: 2))
    }

    @Test("CF-221 the review history in the helper's facts stays English") func factsStayEnglish() {
        var card = TaskItem(id: "CF-12", shortLink: "CF-12", url: URL(string: "cherryflow://card/CF-12")!, project: "Garden", title: "Water schedule", topic: nil,
                            list: .needsYou, phase: nil, status: "", running: false, stuck: nil, since: nil, lastActivity: nil, repo: "acme/garden", pr: nil)
        card.loop = ReviewLoop(reviews: 4, sameCommit: 1, asks: 1, repeated: true, ledger: [])
        var d = Decision(kind: .reviewFailed, question: "q")
        d.card = card
        let facts = withCoreText(Self.pt) { decisionFacts(d, deliverables: [], repo: nil) }
        #expect(facts.reviewHistory == "4 reviews, some findings came back, 1 ask to you. The same findings keep coming back, so the builder is not fixing them. Say what to change, or split the task.")
    }

    // MARK: Helper.swift (F4)

    @Test("CF-221 decodeTalk: every reason the helper gave nothing") func helperProblems() throws {
        func snapshot(_ items: [(String, String)], runs: [String]) throws -> Data {
            try JSONSerialization.data(withJSONObject: ["projection": ["turnItems": items.map { ["type": $0.0, "text": $0.1] }, "runs": runs.map { ["id": "r", "status": $0] }]] as [String: Any])
        }
        let q = helperFollowUp("Why?"), brief = briefMarker + "\nRetell it."
        let cases = [
            try snapshot([("user_message", brief)], runs: ["failed"]),
            try snapshot([("user_message", brief)], runs: ["completed"]),
            try snapshot([("user_message", q)], runs: ["failed"]),
            try snapshot([("user_message", q)], runs: ["completed"]),
            try snapshot([("user_message", q), ("assistant_message", "Because.")], runs: ["completed", "failed"]),
        ]
        let problems = withCoreText(Self.pt) { cases.map { decodeTalk($0)?.problem } }
        #expect(problems.allSatisfy { $0 != nil })
        #expect(Set(problems.compactMap { $0 }).count == 4)
        translated(problems.compactMap { $0 }, "decodeTalk")
        #expect(decodeTalk(cases[3])?.problem == "The helper gave no answer. Ask again, or look at it in T3.")
    }

    // MARK: Counts (F5, F6)

    @Test("CF-221 counts: one key per count, English right with no hook and with a hook that has no translation") func counts() {
        let identity: CoreTextHook = { key, _ in key }
        for hook in [nil, identity] as [CoreTextHook?] {
            func run(_ body: () -> String) -> String { hook.map { withCoreText($0, body) } ?? body() }
            #expect(run { ReviewLoop(reviews: 1, sameCommit: 0, asks: 1, repeated: nil, ledger: []).summary } == "1 review, 1 ask to you.")
            #expect(run { ReviewLoop(reviews: 3, sameCommit: 0, asks: 2, repeated: nil, ledger: []).summary } == "3 reviews, 2 asks to you.")
            #expect(run { countText("%@ also came up in %lld earlier reviews", one: "%@ also came up in %lld earlier review", table: "Decisions", count: 1, "AC3", 1) } == "AC3 also came up in 1 earlier review")
        }
        // With a translation the catalog's own plural forms decide.
        #expect(withCoreText(Self.pt) { countText("%lld reviews", one: "%lld review", table: "Decisions", count: 1, 1) } == "PT:1 reviews")
    }

    @Test("CF-221 a translated count is shown in the user's number format; English without a translation stays as before") func countLocale() {
        let pt: CoreTextHook = { key, _ in key == "%lld reviews" ? "%lld revisões" : key }
        let shown = withCoreText(pt) { countText("%lld reviews", one: "%lld review", table: "Decisions", count: 1000, locale: Locale(identifier: "pt_BR"), 1000) }
        #expect(shown == "1.000 revisões")
        #expect(countText("%lld reviews", one: "%lld review", table: "Decisions", count: 1000, locale: Locale(identifier: "pt_BR"), 1000) == "1000 reviews")
        #expect(inEnglish { countText("%lld reviews", one: "%lld review", table: "Decisions", count: 1000, locale: Locale(identifier: "pt_BR"), 1000) } == "1000 reviews")
    }

    @Test("CF-221 lengths are shown in the user's number format") func lengths() {
        let notes = answerNotes(String(repeating: "a", count: 16_000), AnswerWindow(askAt: asked), kind: .question)
        #expect(notes == ["Agents that start later only see the first 700 characters. This has \(16_000.formatted())."])
        let recorded = withCoreText(Self.pt) { answerNotes(String(repeating: "a", count: 16_000), AnswerWindow(askAt: asked, questions: 1), kind: .question) }
        #expect(recorded == ["PT:Only the first 600 characters are recorded. This has \(16_000.formatted())."])
    }

    // MARK: English stays as it was

    @Test("CF-221 with no hook the texts read as before") func englishUnchanged() {
        #expect(classify(ask: "No green required CI on abc1234", pr: nil).question == "The checks did not turn green. Look again?")
        #expect(answerTarget(.decider) == "the agents")
        #expect(answerTarget(.builder) == "the builder")
        #expect(answerNotes(String(repeating: "a ", count: 400), AnswerWindow(askAt: asked), kind: .question) == ["Agents that start later only see the first 700 characters. This has 799."])
        #expect(ReviewLoop(reviews: 1, sameCommit: 0, asks: 1, repeated: nil, ledger: []).summary == "1 review, 1 ask to you.")
        #expect(trelloBusy == "Trello is asking for fewer requests. Try again in a few minutes.")
    }
}
