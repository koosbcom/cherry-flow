import Foundation
import Testing
@testable import CherryCore

// CF-474: the app reads each open card's PR head and its lint check, and writes a new `Lint:` line whenever the head or the
// verdict changes. Every sample is invented.

private let ci = RepoLint.configured(command: "swiftlint", check: "lint")
private func ok(_ out: String) -> CommandResult { CommandResult(status: 0, out: out, err: "") }

/// Answers `gh pr view` with the head and checks it holds now; records every command.
private final class FakeRunner: CommandRunner, @unchecked Sendable {
    var commands: [[String]] = []
    var answer: CommandResult
    init(_ answer: CommandResult = CommandResult(status: 1, out: "", err: "no answer")) { self.answer = answer }
    func run(_ args: [String], in dir: URL) -> CommandResult { commands.append(args); return answer }
}

/// A `gh pr view --json headRefOid,statusCheckRollup` answer with one check run per pair.
private func view(_ head: String, _ checks: [(name: String, status: String, conclusion: String?)]) -> CommandResult {
    let runs = checks.map { c in
        #"{"__typename":"CheckRun","name":"\#(c.name)","status":"\#(c.status)","conclusion":\#(c.conclusion.map { "\"\($0)\"" } ?? "null")}"#
    }
    return ok(#"{"headRefOid":"\#(head)","statusCheckRollup":[\#(runs.joined(separator: ","))]}"#)
}

/// Reads the PR with the runner, then returns the line the app would write after `comments`.
private func step(_ runner: FakeRunner, _ comments: [TrelloComment], lint: RepoLint = ci) -> String? {
    guard let read = readLintVerdict(repo: "o/r", pr: 7, lint: lint, runner: runner) else { return nil }
    return lintLineToWrite(comments: comments, repo: "o/r", head: read.head, verdict: read.verdict)
}

private func said(_ lines: [String]) -> [TrelloComment] {
    lines.enumerated().map { TrelloComment(at: noon.addingTimeInterval(Double($0.offset) * 60), text: $0.element) }
}

private func task(list: ListKind = .building, pr: String? = "https://github.com/o/r/pull/7", repo: String? = "o/r",
                  created: Date? = noon, lintSetup: Bool = false) -> TaskItem {
    var t = TaskItem(id: "CF-9", shortLink: "CF-9", url: URL(string: "cherryflow://card/CF-9")!, project: "Storefront", title: "A task",
                     topic: nil, list: list, phase: nil, status: "", running: false, stuck: nil, since: nil, lastActivity: nil,
                     repo: repo, pr: pr.flatMap { URL(string: $0) })
    t.cardRepo = repo
    t.created = created
    t.lintSetup = lintSetup
    return t
}

private func rules(lint: Bool = true, since: Date = ago(60)) -> ProjectRulesBook {
    ProjectRulesBook(rules: ["Storefront": ProjectRules(lint: lint, lintSince: lint ? since : nil)])
}

private func book(_ lint: RepoLint = ci) -> LintBook { LintBook(entries: ["o/r": LintBook.Entry(lint: lint, readAt: noon)]) }

@Suite struct LintGateReadTests {
    @Test("S4 FAILURE on head a1 writes a red line once") func redOnce() {
        let runner = FakeRunner(view("a1", [("lint", "COMPLETED", "FAILURE"), ("tests", "COMPLETED", "SUCCESS")]))
        let first = step(runner, [])
        #expect(first == "Lint: o/r: red @a1: check lint is FAILURE")
        #expect(step(runner, said([first ?? ""])) == nil)
        #expect(runner.commands.allSatisfy { Array($0.prefix(4)) == ["gh", "pr", "view", "7"] && $0.contains("o/r") })
        #expect(runner.commands.allSatisfy { $0.last == "headRefOid,statusCheckRollup" })
    }

    @Test("S4 a new head while pending is waiting, then green on the same head") func newHeadPendingThenGreen() {
        var lines = ["Lint: o/r: red @a1: check lint is FAILURE"]
        let runner = FakeRunner(view("b2", [("lint", "IN_PROGRESS", nil)]))
        let waiting = step(runner, said(lines))
        #expect(waiting == "Lint: o/r: waiting @b2: check lint is still pending")
        lines.append(waiting ?? "")
        #expect(step(runner, said(lines)) == nil)
        runner.answer = view("b2", [("lint", "COMPLETED", "SUCCESS")])
        let green = step(runner, said(lines))
        #expect(green == "Lint: o/r: green @b2")
        lines.append(green ?? "")
        #expect(step(runner, said(lines)) == nil)
    }

    @Test("S4 a new head writes a line even with the same verdict") func newHeadSameVerdict() {
        let comments = said(["Lint: o/r: green @b2"])
        #expect(lintLineToWrite(comments: comments, repo: "o/r", head: "c3", verdict: .green) == "Lint: o/r: green @c3")
        #expect(lintLineToWrite(comments: comments, repo: "o/r", head: "b2", verdict: .green) == nil)
        // Another repo's line says nothing about this one.
        #expect(lintLineToWrite(comments: said(["Lint: o/other: green @b2"]), repo: "o/r", head: "b2", verdict: .green) == "Lint: o/r: green @b2")
        // The builder's local run does not stand for the CI check.
        #expect(lintLineToWrite(comments: said(["Lint: o/r: green @b2 (local: swiftlint)"]), repo: "o/r", head: "b2", verdict: .green)
                == "Lint: o/r: green @b2")
    }

    @Test("S4 lint skipped by a filter: waiting, lint did not run on this head") func skippedByFilter() {
        let runner = FakeRunner(view("d4", [("tests", "COMPLETED", "SUCCESS")]))
        #expect(step(runner, []) == "Lint: o/r: waiting @d4: lint did not run on this head")
    }

    @Test("S4 gh fails: no line") func ghFails() {
        let runner = FakeRunner(CommandResult(status: 1, out: "", err: "HTTP 502"))
        #expect(step(runner, []) == nil)
        #expect(runner.commands.count == 1)
        let garbled = FakeRunner(ok("not json"))
        #expect(step(garbled, []) == nil)
    }

    @Test("S4 a repo whose lint has no CI check: no gh call") func noCheckNoCall() {
        let runner = FakeRunner(view("a1", [("lint", "COMPLETED", "SUCCESS")]))
        #expect(readLintVerdict(repo: "o/r", pr: 7, lint: .configured(command: "swiftlint", check: nil), runner: runner) == nil)
        #expect(readLintVerdict(repo: "o/r", pr: 7, lint: .missing, runner: runner) == nil)
        #expect(runner.commands.isEmpty)
        #expect(lintReadJobs(tasks: [task()], rules: rules(), book: book(.configured(command: "swiftlint", check: nil))).isEmpty)
    }

    @Test("S4 the app reads open cards with a PR, of a project with lint on, created since lintSince") func jobs() {
        #expect(lintReadJobs(tasks: [task()], rules: rules(), book: book()) == [LintReadJob(card: "CF-9", repo: "o/r", pr: 7, lint: ci)])
        #expect(lintReadJobs(tasks: [task(list: .done)], rules: rules(), book: book()).isEmpty)
        #expect(lintReadJobs(tasks: [task(list: .discarded)], rules: rules(), book: book()).isEmpty)
        #expect(lintReadJobs(tasks: [task(created: ago(120))], rules: rules(), book: book()).isEmpty)
        #expect(lintReadJobs(tasks: [task(created: nil)], rules: rules(), book: book()).isEmpty)
        #expect(lintReadJobs(tasks: [task(lintSetup: true)], rules: rules(), book: book()).isEmpty)
        #expect(lintReadJobs(tasks: [task(repo: "o/other")], rules: rules(), book: book()).isEmpty)
        #expect(lintReadJobs(tasks: [task()], rules: rules(), book: LintBook()).isEmpty)
        #expect(lintReadJobs(tasks: [task()], rules: rules(), book: book(.missing)).isEmpty)
    }

    @Test("S4 rule off: no job, no gh call") func ruleOff() {
        let runner = FakeRunner(view("a1", [("lint", "COMPLETED", "SUCCESS")]))
        let jobs = lintReadJobs(tasks: [task()], rules: rules(lint: false), book: book())
        #expect(jobs.isEmpty)
        #expect(jobs.compactMap { lintReadLine(job: $0, comments: [], runner: runner) }.isEmpty)
        #expect(runner.commands.isEmpty)
    }

    @Test("S4 a card with lint on and a configured check but no PR: no gh call, no line") func noPR() {
        let runner = FakeRunner(view("a1", [("lint", "COMPLETED", "SUCCESS")]))
        let jobs = lintReadJobs(tasks: [task(pr: nil)], rules: rules(), book: book())
        #expect(jobs.isEmpty)
        #expect(jobs.compactMap { lintReadLine(job: $0, comments: [], runner: runner) }.isEmpty)
        #expect(runner.commands.isEmpty)
    }

    @Test("S4 one read per job gives the line to write") func readLine() {
        let runner = FakeRunner(view("a1", [("lint", "COMPLETED", "SUCCESS")]))
        let job = LintReadJob(card: "CF-9", repo: "o/r", pr: 7, lint: ci)
        #expect(lintReadLine(job: job, comments: [], runner: runner) == "Lint: o/r: green @a1")
        #expect(lintReadLine(job: job, comments: said(["Lint: o/r: green @a1"]), runner: runner) == nil)
        #expect(runner.commands.count == 2)
    }

    @Test("S4 a card's creation comes from Cherry Flow's dateCreated, else from its Trello id") func created() throws {
        let lists = try decodeLists(json(#"[{"name":"Building","cards":[{"id":"CF-9","shortLink":"CF-9","name":"[Storefront] A task","dateLastActivity":"2026-12-08T12:00:00.000Z","dateCreated":"2026-12-08T11:00:00.000Z"},{"id":"6a1b2c3d0000000000000000","shortLink":"abc","name":"[Storefront] B","dateLastActivity":"2026-12-08T12:00:00.000Z"},{"id":"CF-10","shortLink":"CF-10","name":"[Storefront] C","dateLastActivity":"2026-12-08T12:00:00.000Z"}]}]"#))
        let cards = lists[0].cards
        #expect(cards[0].created == ago(60))
        #expect(cards[1].created == Date(timeIntervalSince1970: 0x6a1b2c3d))
        #expect(cards[2].created == nil)
    }
}
