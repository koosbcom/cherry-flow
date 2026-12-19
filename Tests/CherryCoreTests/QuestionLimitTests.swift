import Foundation
import Testing
@testable import CherryCore

/// CF-479: the question limit he picks when he starts a feature.
@Suite struct QuestionLimitTests {
    private func prompt(_ limit: Int?) -> String {
        interviewerPrompt(project: "Garden", description: "Raised beds", attachments: [], repos: ["acme/garden"], history: "", questionLimit: limit)
    }

    @Test("CF-479 no limit keeps the interviewer prompt as it is today") func noLimitIsUnchanged() throws {
        // The golden file was written before the limit existed.
        let golden = try String(contentsOf: packageRoot.appendingPathComponent("Tests/CherryCoreTests/Fixtures/prompts-en/interviewer.txt"), encoding: .utf8)
        let p = interviewerPrompt(project: "Shop", description: "Keep the cart after a restart", attachments: ["https://example.com/spec"], repos: ["acme/shop-api"],
                                  history: "Gift cards: shipped", files: [PromptSamples.file], budget: 5, language: .en, questionLimit: nil)
        #expect(p == golden)
        #expect(prompt(nil) == interviewerPrompt(project: "Garden", description: "Raised beds", attachments: [], repos: ["acme/garden"], history: ""))
        #expect(!prompt(nil).contains("Limit:"))
    }

    @Test("CF-479 a limit of N puts N and the rule to stop and propose the lock in the prompt") func limitInPrompt() {
        let p = prompt(5)
        #expect(p.contains("at most 5 questions"))
        #expect(p.contains("propose the lock by question 5 at the latest; never ask more than 5"))
        #expect(p.contains("Ask the most important questions first"))
        #expect(p.contains("[NEEDS CLARIFICATION: <what is open>") && p.contains("\"needsClarification\""))
        #expect(prompt(1).contains("at most 1 question in this interview"))
        // Only the limit line is added.
        #expect(p.replacingOccurrences(of: "\n- " + limitRule(5), with: "") == prompt(nil))
    }

    @Test("CF-479 the turn caps the budget at the limit and asks for the lock once it is reached") func turnAtLimit() {
        var d = FeatureDraft(id: "x", project: "Garden", description: "d", at: noon)
        d.size = .large
        #expect(interviewerTurn(draft: d) == { var e = d; e.questionLimit = nil; return interviewerTurn(draft: e) }())
        d.questionLimit = 3
        #expect(interviewerTurn(draft: d).contains("first question of about 3 for a large feature. He allows at most 3."))
        let q = { (i: Int) in FeatureQuestion(id: "Q\(i)", text: "q\(i)", why: "", recommended: .init(label: "a"), alternatives: []) }
        d.asked = [q(1), q(2), q(3)]
        let a = FeatureAnswer(question: "Q3", chosen: ["a"], typed: nil, tookRecommendation: true, at: noon)
        let t = interviewerTurn(answer: a, draft: d)
        #expect(t.contains("reached his limit: reply with `proposeLock` now and ask nothing more"))
        #expect(t.contains("[NEEDS CLARIFICATION"))
    }

    @Test("CF-479 the form refuses zero, negatives and text, and takes empty as no limit") func parsing() {
        #expect(parseQuestionLimit("") == .none)
        #expect(parseQuestionLimit("  ") == .none)
        #expect(parseQuestionLimit("No limit") == .none)
        #expect(parseQuestionLimit("sem limite") == .none)
        #expect(parseQuestionLimit("5") == .limit(5))
        #expect(parseQuestionLimit(" 12 ") == .limit(12))
        for bad in ["0", "-3", "abc", "3.5", "+4", "٣", "99999999999999999999999"] { #expect(parseQuestionLimit(bad) == .invalid, "\(bad)") }
        var form = FeatureStartForm(project: "Garden", text: "Raised beds")
        #expect(form.ready && form.limit == .none && form.limit.value == nil)
        form.limitText = "0"
        #expect(!form.ready)
        form.limitText = "4"
        #expect(form.ready && form.limit.value == 4)
    }

    @Test("CF-479 the limit is saved with the draft and read back after a restart") func persisted() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("cf479-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = featureDraftsFile(folder: folder, board: "Garden")
        var book = FeatureDrafts()
        var d = FeatureDraft(id: "a", project: "Garden", description: "d", at: noon)
        d.questionLimit = 6
        book.save(d)
        book.save(FeatureDraft(id: "b", project: "Garden", description: "d", at: noon))
        try saveFeatureDrafts(book, to: file)
        let loaded = try loadFeatureDrafts(from: file, now: noon).drafts
        #expect(loaded.draft("a")?.questionLimit == 6)
        #expect(loaded.draft("b")?.questionLimit == nil)
        // A draft saved before the limit existed loads with none.
        var o = try JSONSerialization.jsonObject(with: JSONEncoder().encode(d)) as! [String: Any]
        o["questionLimit"] = nil
        let old = try JSONDecoder().decode(FeatureDraft.self, from: JSONSerialization.data(withJSONObject: o))
        #expect(old.questionLimit == nil)
    }

    @Test("CF-479 the progress line never counts past the limit") func progress() {
        var d = FeatureDraft(id: "x", project: "Garden", description: "d", at: noon)
        #expect(questionCount(d) == (1, nil, true))
        d.size = .medium
        #expect(questionCount(d) == (1, 7, true))
        d.questionLimit = 10 // above the budget: the budget still shows
        #expect(questionCount(d) == (1, 7, true))
        d.questionLimit = 3
        #expect(questionCount(d) == (1, 3, false))
        d.answers = (1...5).map { FeatureAnswer(question: "Q\($0)", chosen: ["a"], typed: nil, tookRecommendation: true, at: noon) }
        let c = questionCount(d)
        #expect(c.n == 3 && c.of == 3 && !c.about)
        d.size = nil
        #expect(questionCount(d).of == 3)
        // F4: a budget under the limit still never counts past the limit.
        d.size = .small; d.questionLimit = 5
        let e = questionCount(d)
        #expect(e.n == 5 && e.of == 4 && e.about)
    }

    private func q(_ i: Int, _ field: DeliverableField? = nil) -> FeatureQuestion {
        FeatureQuestion(id: "Q\(i)", text: "q\(i)", why: "", field: field, recommended: .init(label: "a"), alternatives: [])
    }

    @Test("CF-479 F1 at the limit only a lock is taken, after an answer, a reopen, one more thing or in the sample") func capEverywhere() {
        var d = FeatureDraft(id: "x", project: "Garden", description: "d", at: noon)
        d.questionLimit = 1
        #expect(interviewerTurnKinds(d) == ["question", "proposeLock"])
        let r1 = d.apply(.question(q(1, .promise)), revision: d.revision, now: noon)
        #expect(r1)
        #expect(interviewerTurnKinds(d) == ["proposeLock"])
        let r2 = d.answer(FeatureAnswer(question: "Q1", chosen: ["a"], tookRecommendation: true, at: noon), now: noon)
        #expect(r2)
        let r3 = d.apply(.question(q(2)), revision: d.revision, now: noon)
        #expect(!r3 && d.asked.count == 1 && d.open == nil)
        let r4 = d.apply(.question(q(1, .promise)), revision: d.revision, now: noon)
        #expect(r4) // the same question rewritten is still taken
        d.open = nil
        let reopen = interviewerTurn(reopen: .promise, draft: d)
        #expect(reopen.contains("do not ask about it: reply with `proposeLock` now") && !reopen.contains("Number this question"))
        let more = interviewerTurn(more: "also pots", draft: d)
        #expect(more.contains("reached his limit") && !more.contains("ask about it") && !more.contains("Number this question"))
        // Without a limit both stay as they were.
        var free = d; free.questionLimit = nil
        #expect(interviewerTurn(reopen: .promise, draft: free).contains("Ask about the promise line first"))
        #expect(interviewerTurnKinds(free) == ["question", "proposeLock"])
        // The sample interviewer proposes the lock, with the questions it skipped as open points.
        guard case let .proposeLock(p) = SampleFeature.reply(.interviewer, draft: d, expecting: interviewerTurnKinds(d), reopened: .promise, repo: "acme/garden") else {
            Issue.record("the sample asked past the limit"); return
        }
        #expect((p.needsClarification ?? []).allSatisfy { $0.hasPrefix("[NEEDS CLARIFICATION:") } && !(p.needsClarification ?? []).isEmpty)
    }

    @Test("CF-479 F2/F3 open points are their own list: kept with stages, past a reopened line, and saved") func openPoints() throws {
        let reply = "=== REPLY ===\n" + #"{"kind":"proposeLock","deliverable":{"feature":"Beds","name":"Beds","promise":"p","scenarios":[{"id":"S1","text":"a"},{"id":"S2","text":"b"}],"runsIn":"stages","outOfScope":[],"defaulted":["link"],"needsClarification":["[NEEDS CLARIFICATION: which beds — default: all — owner: Sergio]"]}}"# + "\n=== END ==="
        let parsed = parseFeatureReply(reply, expecting: ["proposeLock"])
        guard case let .success(.proposeLock(p)) = parsed else { Issue.record("not a lock: \(parsed)"); return }
        #expect(p.needsClarification == ["[NEEDS CLARIFICATION: which beds — default: all — owner: Sergio]"])
        if case .success = parseFeatureReply(reply.replacingOccurrences(of: "[NEEDS CLARIFICATION: which", with: "which"), expecting: ["proposeLock"]) { Issue.record("a malformed open point was taken") }
        var d = FeatureDraft(id: "x", project: "Garden", description: "d", at: noon)
        d.questionLimit = 1
        d.deliverable.stages = [StageChoice(kind: .prod, on: true)]
        let r5 = d.apply(.question(q(1, .promise)), revision: d.revision, now: noon)
        #expect(r5)
        let r6 = d.answer(FeatureAnswer(question: "Q1", chosen: ["a"], tookRecommendation: true, at: noon), now: noon)
        #expect(r6)
        let r7 = d.reopen(field: .promise, now: noon)
        #expect(r7 == .promise)
        let r8 = d.apply(.proposeLock(p), revision: d.revision, now: noon)
        #expect(r8)
        // His points first, then the reopened line, which the limit keeps from being asked again.
        let expected = p.needsClarification! + ["[NEEDS CLARIFICATION: the promise line was not settled before the question limit — default: none — owner: Sergio]"]
        #expect(d.deliverable.needsClarification == expected)
        #expect(d.deliverable.stages == [StageChoice(kind: .prod, on: true)])
        #expect(deliverableText(d.deliverable).hasSuffix("Needs clarification:\n- " + expected.joined(separator: "\n- ")))
        let back = try JSONDecoder().decode(FeatureDraft.self, from: JSONEncoder().encode(d))
        #expect(back.deliverable.needsClarification == expected)
        // A deliverable saved before the list existed has none, and its text is as it was.
        #expect(!deliverableText(DeliverableDraft(name: "n")).contains("Needs clarification"))
    }

    @Test("CF-479 F3 \"That's enough\" at the limit records the open question and empty lines as needing clarification") func enoughAtLimit() {
        var d = FeatureDraft(id: "x", project: "Garden", description: "d", at: noon)
        d.questionLimit = 1
        let r9 = d.apply(.question(q(1, .promise)), revision: d.revision, now: noon)
        #expect(r9)
        let r10 = d.enough(now: noon)
        #expect(r10)
        let points = d.deliverable.needsClarification ?? []
        #expect(points.first == "[NEEDS CLARIFICATION: q1 — default: a — owner: Sergio]")
        #expect(points.contains("[NEEDS CLARIFICATION: the scenarios line was not settled before the question limit — default: none — owner: Sergio]"))
        #expect(!points.contains { $0.contains("the promise line") })
        // Below the limit, or with none, "That's enough" is as it was.
        var free = FeatureDraft(id: "y", project: "Garden", description: "d", at: noon)
        let r11 = free.apply(.question(q(1, .promise)), revision: free.revision, now: noon)
        #expect(r11)
        let r12 = free.enough(now: noon)
        #expect(r12 && free.deliverable.needsClarification == nil)
    }

    @Test("CF-479 F3 a line reopened at the limit is listed as open, in the lock proposal and with \"That's enough\"") func reopenedAtLimit() {
        var d = FeatureDraft(id: "x", project: "Garden", description: "d", at: noon)
        d.questionLimit = 1
        d.deliverable.stages = [StageChoice(kind: .prod, on: true)]
        let asked = d.apply(.question(q(1, .promise)), revision: d.revision, now: noon)
        let answered = d.answer(FeatureAnswer(question: "Q1", chosen: ["a"], tookRecommendation: true, at: noon), now: noon)
        let reopened = d.reopen(field: .promise, now: noon)
        #expect(asked && answered && reopened == .promise)
        // The sample board, as he would see it: the proposal that follows the reopen lists the promise.
        guard case let .proposeLock(p) = SampleFeature.reply(.interviewer, draft: d, expecting: interviewerTurnKinds(d), reopened: .promise, repo: "acme/garden") else {
            Issue.record("the sample asked past the limit"); return
        }
        var sampled = d
        let took = sampled.apply(.proposeLock(p), revision: sampled.revision, now: noon)
        #expect(took && sampled.deliverable.promise.isEmpty)
        #expect(sampled.deliverable.needsClarification?.contains("[NEEDS CLARIFICATION: the promise line was not settled before the question limit — default: none — owner: Sergio]") == true)
        // A proposal with no open points still gets the reopened line.
        var plain = d
        let tookPlain = plain.apply(.proposeLock(DeliverableDraft(feature: "Beds", name: "n")), revision: plain.revision, now: noon)
        #expect(tookPlain && plain.deliverable.needsClarification == ["[NEEDS CLARIFICATION: the promise line was not settled before the question limit — default: none — owner: Sergio]"])
        // "That's enough" with the stages reopened: where it runs is listed although the stages still show.
        var staged = d
        let again = staged.reopen(field: .runsIn, now: noon)
        let enough = staged.enough(now: noon)
        #expect(again == .runsIn && enough)
        let points = staged.deliverable.needsClarification ?? []
        #expect(points.contains("[NEEDS CLARIFICATION: the runsIn line was not settled before the question limit — default: Production — owner: Sergio]"))
        #expect(points.contains("[NEEDS CLARIFICATION: the promise line was not settled before the question limit — default: none — owner: Sergio]"))
    }

    @Test("CF-479 F5 the new interviewer text is listed as machine-read, as the Swift literal spells it") func machineRead() throws {
        let lines = try sourceLines("Sources/CherryCore/FeaturePrompts.swift")
        // Without the list the instruction is flagged, so the check below really covers it.
        #expect(untranslatedSentences(in: lines, allow: "None").contains { $0.hasPrefix("If points are still open when you reach the limit") })
        let flagged = untranslatedSentences(in: lines, allow: "Feature")
        let ours = ["If points are still open", "Limit: Sergio allows", "He reopened the \\() line, but he allows", "You have asked \\() questions and he allows",
                    "If it changes the deliverable, propose the lock again", "He allows at most", ", and he allows at most", "Needs clarification:"]
        #expect(flagged.filter { f in ours.contains { f.hasPrefix($0) } } == [])
        for file in ["Sources/CherryCore/FeatureDrafts.swift", "Sources/CherryCore/SampleFeatureReplies.swift", "Sources/CherryCore/FeatureStart.swift"] {
            #expect(!untranslatedSentences(in: try sourceLines(file), allow: "Feature").contains { $0.contains("limit") || $0.contains("NEEDS CLARIFICATION") }, "\(file)")
        }
    }

    @Test("CF-479 F6 the point for a reopened line names what the lock keeps: Production for where it runs") func keptDefault() {
        var d = FeatureDraft(id: "x", project: "Garden", description: "d", at: noon)
        d.questionLimit = 1
        d.deliverable.runsIn = .production
        d.deliverable.name = "Raised beds"
        let asked = d.apply(.question(q(1, .runsIn)), revision: d.revision, now: noon)
        let answered = d.answer(FeatureAnswer(question: "Q1", chosen: ["production"], tookRecommendation: true, at: noon), now: noon)
        let reopened = d.reopen(field: .runsIn, now: noon)
        let renamed = d.reopen(field: .name, now: noon)
        let enough = d.enough(now: noon)
        d.lock(now: noon)
        #expect(asked && answered && reopened == .runsIn && renamed == .name && enough && d.locked)
        #expect(d.deliverable.runsIn == .production)
        let points = d.deliverable.needsClarification ?? []
        #expect(points.contains("[NEEDS CLARIFICATION: the runsIn line was not settled before the question limit — default: Production — owner: Sergio]"))
        #expect(points.contains("[NEEDS CLARIFICATION: the name line was not settled before the question limit — default: none — owner: Sergio]"))
        // A reopened line the proposal does not fill keeps nothing, so its point says none.
        var t = FeatureDraft(id: "y", project: "Garden", description: "d", at: noon)
        t.questionLimit = 1
        let tAsked = t.apply(.question(q(1, .promise)), revision: t.revision, now: noon)
        let tAnswered = t.answer(FeatureAnswer(question: "Q1", chosen: ["a"], tookRecommendation: true, at: noon), now: noon)
        let tReopened = t.reopen(field: .promise, now: noon)
        let tTook = t.apply(.proposeLock(DeliverableDraft(feature: "Beds", name: "n", runsIn: .test("staging"))), revision: t.revision, now: noon)
        #expect(tAsked && tAnswered && tReopened == .promise && tTook)
        #expect(t.deliverable.needsClarification == ["[NEEDS CLARIFICATION: the promise line was not settled before the question limit — default: none — owner: Sergio]"])
    }

    /// Limit 1, the first question answered, then «Onde roda» reopened: the draft as the stage cases below need it.
    private func reopenedRunsIn(_ stages: [StageChoice], runsIn: RunsIn? = nil) -> FeatureDraft {
        var d = FeatureDraft(id: "x", project: "Garden", description: "d", at: noon)
        d.questionLimit = 1
        d.deliverable.stages = stages
        d.deliverable.runsIn = runsIn
        let asked = d.apply(.question(q(1, .promise)), revision: d.revision, now: noon)
        let answered = d.answer(FeatureAnswer(question: "Q1", chosen: ["a"], tookRecommendation: true, at: noon), now: noon)
        let reopened = d.reopen(field: .runsIn, now: noon)
        #expect(asked && answered && reopened == .runsIn)
        return d
    }

    private func runsInPoints(_ d: FeatureDraft) -> [String] { (d.deliverable.needsClarification ?? []).filter { $0.contains("the runsIn line") } }

    @Test("CF-479 F6 with stages, the runsIn point's default comes from the stages alone") func stageDefaults() {
        let point = { (v: String) in "[NEEDS CLARIFICATION: the runsIn line was not settled before the question limit — default: \(v) — owner: Sergio]" }
        // 1. The app's default stages, prod on.
        let defaults = defaultStageChoices(nil)
        #expect(defaults.contains { $0.kind == .prod && $0.on })
        var one = reopenedRunsIn(defaults)
        let enoughOne = one.enough(now: noon)
        #expect(enoughOne && runsInPoints(one) == [point("Production")])
        // 2. Only dev on, in staging.
        var two = reopenedRunsIn([StageChoice(kind: .local, on: false, reason: "r"), StageChoice(kind: .dev, on: true, environment: "staging"),
                                  StageChoice(kind: .prod, on: false, reason: "r")])
        let tookTwo = two.apply(.proposeLock(DeliverableDraft(feature: "Beds", name: "n")), revision: two.revision, now: noon)
        #expect(tookTwo && runsInPoints(two) == [point("staging")])
        // 3. Every stage off while runsIn says production: none, by the proposal and by "That's enough".
        let off = StageKind.allCases.map { StageChoice(kind: $0, on: false, reason: "r") }
        var proposed = reopenedRunsIn(off, runsIn: .production)
        proposed.deliverable.runsIn = .production // reopening cleared it; the stages alone must decide
        let tookThree = proposed.apply(.proposeLock(DeliverableDraft(feature: "Beds", name: "n")), revision: proposed.revision, now: noon)
        #expect(tookThree && proposed.deliverable.runsIn == .production && runsInPoints(proposed) == [point("none")])
        var enough = reopenedRunsIn(off, runsIn: .production)
        let saidEnough = enough.enough(now: noon)
        #expect(saidEnough && enough.deliverable.runsIn == .production && runsInPoints(enough) == [point("none")])
    }
}
