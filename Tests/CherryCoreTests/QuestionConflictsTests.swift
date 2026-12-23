import Foundation
import Testing
@testable import CherryCore

// A question on a card with a pull request is checked for merge conflicts before the user sees it. Every repo, PR and
// thread here is invented.

private let pr = URL(string: "https://github.com/acme/garden/pull/17")!
private let head = "b7537e4aa11bb22cc33dd44ee55ff66778899001"
private let failed = "Stopped after 3 blocks. Builder is blocked (agent-error): error"
private let conflicting = PRMergeState(mergeable: "CONFLICTING", mergeStateStatus: "DIRTY", headRefOid: head, baseRefName: "feature/faster-board")
private let clean = PRMergeState(mergeable: "MERGEABLE", mergeStateStatus: "CLEAN", headRefOid: head, baseRefName: "main")
private let files = [ConflictSideSummary(file: "Sources/Board.swift", baseIntent: "feat: startup", branchIntent: "fix: reuse columns")]

private func state(resume: String = "building", phase: Phase = .asking, builder: String? = "thread-b", url: URL? = pr, scoped: Bool = false) -> [String: CardState] {
    ["CF-17": CardState(shortLink: "CF-17", repo: "acme/garden", phase: phase, askAt: ago(1), builder: builder, pr: url, resumeTo: resume, scopedReview: scoped)]
}

private func asked(_ text: String = failed, minutes: Double = 1, resume: String = "building") -> Decision {
    var d = classify(ask: text, pr: pr)
    d.card = TaskItem(id: "CF-17", shortLink: "CF-17", url: URL(string: "cherryflow://card/CF-17")!, project: "Garden", title: "Faster board", topic: nil,
                      list: .needsYou, phase: .asking, status: "", running: false, stuck: nil, since: nil, lastActivity: nil, repo: "acme/garden", pr: pr)
    d.ask = TrelloComment(at: ago(minutes), text: text, id: "c17")
    d.answer = .yes(AnswerWindow(askAt: ago(minutes), resumeTo: resume))
    return d
}

private func job(_ d: Decision = asked()) -> QuestionConflictJob { QuestionConflictJob(card: "CF-17", title: "Faster board", pr: pr, ask: d.ask!, repo: "acme/garden") }

private actor Sent {
    var texts: [String] = []
    func add(_ t: String) { texts.append(t) }
}

private func check(_ current: Result<PRMergeState, SendBackProblem>, marker: String? = nil, previous: QuestionCheck? = nil, refuse: Bool = false,
                   found: [ConflictSideSummary] = files) async -> (outcome: QuestionConflictOutcome, sent: [String]) {
    let sent = Sent()
    let outcome = await checkQuestionConflict(job(), sentMarker: marker, previous: previous, now: noon, board: "cherry", readPR: { current },
                                              answer: { await sent.add($0); return refuse ? SendBackProblem(message: "no") : nil }, inspectConflicts: { _ in found })
    return (outcome, await sent.texts)
}

@Suite struct QuestionConflictsTests {
    @Test("a new question on a card with a PR waits for the check, and shows once the PR merges cleanly") func waitsForCheck() async {
        let d = asked()
        var ledger = SendBackLedger()
        #expect(questionConflictJobs(decisions: [d], cards: state(), ledger: ledger, now: noon) == [job(d)])
        #expect(questionCheckedDecisions([d], cards: state(), ledger: ledger, now: noon).isEmpty)
        let shown = withPendingApprovals([d], offered: [])
        #expect(shown.map(\.question) == ["Checking for merge conflicts"] && shown[0].reason.contains("question") && shown[0].ask == nil)

        let r = await check(.success(clean))
        guard case .checked(let c) = r.outcome else { Issue.record("\(r)"); return }
        #expect(r.sent.isEmpty && c.conflict == nil)
        ledger.questionChecks["CF-17"] = c
        #expect(questionCheckedDecisions([d], cards: state(), ledger: ledger, now: noon, board: "cherry") == [d])
        // Read again later: the base may have moved on.
        #expect(questionConflictJobs(decisions: [d], cards: state(), ledger: ledger, now: noon, board: "cherry").isEmpty)
        #expect(questionConflictJobs(decisions: [d], cards: state(), ledger: ledger, now: noon.addingTimeInterval(121), board: "cherry").count == 1)
        // A newer question is checked for itself.
        var newer = d
        newer.ask?.id = "c18"
        #expect(questionCheckedDecisions([newer], cards: state(), ledger: ledger, now: noon, board: "cherry").isEmpty)
    }

    @Test("a conflict goes to the builder by itself, once per head") func sendsOnce() async {
        let first = await check(.success(conflicting))
        guard case .sent(let c, let sentHead) = first.outcome else { Issue.record("\(first)"); return }
        #expect(sentHead == head && c.conflict == conflicting && first.sent.count == 1)
        let text = first.sent[0]
        #expect(text.contains(pr.absoluteString) && text.contains("merge origin/feature/faster-board") && text.contains("not pushed"))

        let marker = conflictSentMarker(pr: pr, head: head)
        let again = await check(.success(conflicting), marker: marker)
        guard case .checked(let stuck) = again.outcome else { Issue.record("\(again)"); return }
        #expect(again.sent.isEmpty && stuck.help?.conflicts == files)
        // The files are not worked out again while nothing changed.
        let third = await check(.success(conflicting), marker: marker, previous: stuck, found: [])
        guard case .checked(let kept) = third.outcome else { Issue.record("\(third)"); return }
        #expect(kept.help == stuck.help)
        // A new head that conflicts goes to the builder again.
        var pushed = conflicting
        pushed.headRefOid = "cc" + head.dropFirst(2)
        #expect(await check(.success(pushed), marker: marker).sent.count == 1)
    }

    @Test("an unread or undecided PR, or an answer that did not go, is tried again; a closed PR holds nothing up") func retries() async {
        #expect(await check(.failure(SendBackProblem(message: "offline"))).outcome == .retry(60))
        #expect(await check(.success(PRMergeState(mergeable: "UNKNOWN", mergeStateStatus: "UNKNOWN", headRefOid: head))).outcome == .retry(15))
        #expect(await check(.success(conflicting), refuse: true).outcome == .retry(60))
        var merged = conflicting
        merged.state = "MERGED"
        let r = await check(.success(merged))
        #expect(r.sent.isEmpty && r.outcome == .checked(QuestionCheck(pr: pr, ask: job().ask, at: noon, board: "cherry")))
        // Never hidden for good.
        let old = asked(minutes: 11)
        #expect(questionCheckedDecisions([old], cards: state(), ledger: SendBackLedger(), now: noon) == [old])
    }

    @Test("a conflict the builder left says so, and its first choice tells the builder") func stuckQuestion() async throws {
        let r = await check(.success(conflicting), marker: conflictSentMarker(pr: pr, head: head))
        guard case .checked(let c) = r.outcome else { Issue.record("\(r)"); return }
        var ledger = SendBackLedger()
        ledger.questionChecks["CF-17"] = c
        let d = try #require(questionCheckedDecisions([asked()], cards: state(), ledger: ledger, now: noon).first)
        #expect(d.question.contains("merge conflicts") && d.reason.contains("Sources/Board.swift") && !d.lowRisk && d.ask != nil)
        #expect(d.recommended?.key == "Ask the builder to resolve the conflict")
        let first = try #require(d.recommended)
        guard case .copyAndOpen(let text) = first.action else { Issue.record("no reply"); return }
        #expect(carriesConflict(text) && d.offers(first))
        #expect(!d.alternatives.contains { $0.key == "Try again" })

        // A real question keeps its words and its own recommendation.
        let real = asked("Builder asks: round per line?\nRecommendation: round per line")
        let q = try #require(questionCheckedDecisions([real], cards: state(), ledger: ledger, now: noon).first)
        #expect(q.question == real.question && q.alternatives.first == real.recommended)
        #expect(try JSONDecoder().decode(SendBackLedger.self, from: JSONEncoder().encode(ledger)) == ledger)
    }

    @Test("any answer on a conflicting card carries the conflict to the builder") func answersCarryIt() throws {
        let ask = job().ask, c = QuestionCheck(pr: pr, ask: ask, at: noon, conflict: conflicting)
        let bare = answerWithConflict("Retry from where you stopped.", ask: ask, check: c)
        #expect(bare.hasPrefix("Resolve the merge conflict first:"))
        let typed = answerWithConflict("drop F3", ask: ask, check: c)
        #expect(typed.hasPrefix("drop F3\n\nResolve the merge conflict first:"))
        #expect(answerWithConflict(typed, ask: ask, check: c) == typed)
        #expect(answerWithConflict("yes", ask: ask, check: nil) == "yes")
        #expect(answerWithConflict("yes", ask: ask, check: QuestionCheck(pr: pr, ask: ask, at: noon)) == "yes")
        #expect(answerWithConflict("yes", ask: TrelloComment(at: noon, text: "other", id: "c99"), check: c) == "yes")

        // The dispatcher reads it as an answer, and a builder that starts over sees the steps in the 700 characters it gets.
        #expect(!looksSigned(bare) && answerProblem(bare, AnswerWindow(askAt: noon, resumeTo: "building")) == nil)
        let steps = try #require(bare.range(of: "as MERGEABLE."))
        #expect(bare[..<steps.upperBound].utf16.count <= 700)
        #expect(!bare.contains(/\bF\d/))
        // On a question that resumes to the checks nobody reads the answer, so it follows as an override, from a button too.
        let ci = AnswerWindow(askAt: noon, resumeTo: "ci")
        #expect(overrideAfter(bare, typed: false, window: ci) == "override: " + bare)
        #expect(overrideAfter("Retry the checks.", typed: false, window: ci) == nil)
    }

    @Test("questions whose answer cannot reach the builder are left alone") func leftAlone() {
        let d = asked()
        func jobs(_ d: Decision, _ s: [String: CardState], busy: Set<String> = []) -> Int { questionConflictJobs(decisions: [d], cards: s, ledger: SendBackLedger(), busy: busy, now: noon).count }
        #expect(jobs(d, state(resume: "ci")) == 1)
        for s in [state(resume: "merge"), state(resume: "stage"), state(resume: "starting"), state(phase: .approval), state(builder: nil), state(url: nil), state(scoped: true)] {
            #expect(jobs(d, s) == 0)
            #expect(questionCheckedDecisions([d], cards: s, ledger: SendBackLedger(), now: noon) == [d])
        }
        #expect(jobs(d, state(), busy: ["CF-17"]) == 0)
        var answered = d
        answered.answer = .no("You already answered this.")
        #expect(jobs(answered, state()) == 0)
    }

    @Test("a conflict standing in for an approval can go back to the builder with a note") func helpCanGoBack() {
        var approval = classify(ask: "approve to ship. Verifier PASS on b7537e4.", pr: pr)
        approval.card = asked().card
        let help = ConflictHelpState(pr: pr, baseBranch: "main", head: head, ask: nil, reason: "r", conflicts: files, helpText: "h")
        #expect(conflictHelpDecision(from: approval, help: help).canSendBack)
        #expect(!asked().canSendBack)
    }

    @Test("the app checks questions, sends the conflict with every answer, and its text is translated or machine-read") func wiring() throws {
        func source(_ path: String) throws -> String { try String(contentsOf: packageRoot.appendingPathComponent(path), encoding: .utf8) }
        let app = try source("Sources/CherryFlow/AppModel.swift")
        #expect(app.contains("questionCheckedDecisions(") && app.contains("answerWithConflict(item.text") && app.contains("send(going, from: from)"))
        #expect(try source("Sources/CherryFlow/AppModel+SendBack15.swift").contains("checkQuestionConflicts(data, now)"))
        #expect(try source("Sources/CherryStore/RemoteRoutes.swift").contains("questionCheckedDecisions("))
        #expect(untranslatedSentences(in: try sourceLines("Sources/CherryCore/QuestionConflicts.swift"), allow: "QuestionConflicts") == [])
        let glue = try sourceLines("Sources/CherryFlow/AppModel+QuestionConflicts.swift")
        #expect(unlocalizedLiterals(in: glue) == [] && untranslatedSentences(in: glue, allow: "SendBack") == [])
    }
}
