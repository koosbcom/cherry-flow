import Foundation
import Testing
@testable import CherryCore

// CF-277: the app opens or updates the single PR of each repo when a task finishes. The shell is faked.
private final class FakeRunner: CommandRunner, @unchecked Sendable {
    var commands: [[String]] = []
    let answer: ([String]) -> CommandResult
    init(_ answer: @escaping ([String]) -> CommandResult) { self.answer = answer }
    func run(_ args: [String], in dir: URL) -> CommandResult { commands.append(args); return answer(args) }
}
private func ok(_ out: String = "") -> CommandResult { CommandResult(status: 0, out: out, err: "") }

private let app = "acme/garden-app", api = "acme/garden-api"

private func seen(_ title: String, _ stage: CardStage) -> SeenCard { SeenCard(title: title, shortLink: title, stage: stage, started: true) }

/// A deliverable with two tasks done in the app repo, one done in the api repo, one still building, and a prod stage card.
private func garden(single: Bool? = true) -> Deliverable {
    var d = Deliverable(project: "Garden", feature: "Saved cart", name: "Saved cart")
    d.singlePR = single
    d.cards = ["GA-1": seen("Cart table", .done), "GA-2": seen("Cart screen", .done), "GA-3": seen("Cart api", .done),
               "GA-4": seen("Cart badge", .moving), "GA-9": seen("Production", .done)]
    d.stages = [Stage(kind: .prod, card: "GA-9")]
    return d
}
private let repos = ["GA-1": app, "GA-2": app, "GA-3": api, "GA-4": app, "GA-9": app]

private func dispatcher() -> DispatcherData {
    DispatcherData(cards: [
        // Finished second, two rounds, a finding fixed on the way.
        "GA-1": CardState(shortLink: "GA-1", repo: app, phase: .done, doneAt: ago(10), verifier: "t-1",
                          pr: URL(string: "https://github.com/acme/garden-app/pull/7"), reviews: 2,
                          ledger: [LedgerFinding(id: "F1", text: "missing index", status: "fixed", round: 1)]),
        // Finished first, one round, nothing found.
        "GA-2": CardState(shortLink: "GA-2", repo: app, phase: .done, doneAt: ago(30), verifier: "t-2",
                          pr: URL(string: "https://github.com/acme/garden-app/pull/9"), reviews: 1),
        "GA-3": CardState(shortLink: "GA-3", repo: api, phase: .done, doneAt: ago(20), pr: URL(string: "https://github.com/acme/garden-api/pull/3"), reviews: 1),
        "GA-4": CardState(shortLink: "GA-4", repo: app, phase: .building, pr: URL(string: "https://github.com/acme/garden-app/pull/11")),
        "GA-9": CardState(shortLink: "GA-9", repo: app, phase: .done, doneAt: ago(1)),
    ])
}

/// Answers `gh pr view <n> --json commits` with commits that name the PR, so a mix-up shows.
private func commitsByPR() -> FakeRunner {
    FakeRunner { args in
        guard args.starts(with: ["gh", "pr", "view"]), args.count > 3 else { return CommandResult(status: 1, out: "", err: "unexpected") }
        let n = args[3]
        return ok(#"{"commits":[{"oid":"\#(n)aaaaaaaa","messageHeadline":"test: pr \#(n) (red)"},{"oid":"\#(n)bbbbbbbb","messageHeadline":"feat: pr \#(n)"}]}"#)
    }
}

/// Answers commits for `gh pr view`, and `other` for every other command.
private func commitsOr(_ other: @escaping ([String]) -> CommandResult) -> FakeRunner {
    let commits = commitsByPR()
    return FakeRunner { args in args.starts(with: ["gh", "pr", "view"]) ? commits.answer(args) : other(args) }
}

/// Counts how many works run at once.
private actor Overlap {
    var now = 0, most = 0
    func enter() { now += 1; most = max(most, now) }
    func leave() { now -= 1 }
}

@Suite struct SinglePRGlueTests {
    @Test("S2 tarefa concluída abre ou atualiza o PR único") func stepPerRepo() {
        let d = garden()
        let done: Set<String> = ["GA-1", "GA-2", "GA-3", "GA-9"]
        let actions = singlePRStep(for: d, doneCards: done, seen: [], repos: repos)
        #expect(actions == [.ensure(repo: api), .updateBody(repo: api), .ensure(repo: app), .updateBody(repo: app)])
        // Everything already seen: nothing to do.
        #expect(singlePRStep(for: d, doneCards: done, seen: done, repos: repos).isEmpty)
        // Only GA-2 is new: only its repo moves. The stage card never counts.
        #expect(singlePRStep(for: d, doneCards: done, seen: ["GA-1", "GA-3"], repos: repos) == [.ensure(repo: app), .updateBody(repo: app)])
        #expect(singlePRStep(for: d, doneCards: ["GA-9"], seen: [], repos: repos).isEmpty)
        // A done card the deliverable does not hold, or one without a repo, does nothing.
        #expect(singlePRStep(for: d, doneCards: ["XX-1"], seen: [], repos: ["XX-1": app]).isEmpty)
        #expect(singlePRStep(for: d, doneCards: ["GA-1"], seen: [], repos: [:]).isEmpty)
    }

    @Test("S2 tarefas montadas do dispatcher com commits e revisão de cada uma") func tasksFromDispatcher() async throws {
        let runner = commitsByPR()
        // GA-1 failed a first review, then passed after the fix; GA-2 was let through by Sergio after a FAIL.
        let comments = ["GA-1": [TrelloComment(at: ago(40), text: "Dispatcher | Verifier: FAIL (send-back 1/3). Findings sent to builder:\nF1. missing index"),
                                 TrelloComment(at: ago(11), text: "Dispatcher | Verifier PASS and every check green. Merged the PR.")],
                        "GA-2": [TrelloComment(at: ago(35), text: "Dispatcher | Verifier: FAIL (send-back 3/3). Findings sent to builder:\nF1. naming"),
                                 TrelloComment(at: ago(31), text: "Sergio: ship it")]]
        let tasks = try await singlePRTasks(for: garden(), repo: app, dispatcher: dispatcher(), titles: ["GA-1": "Cart table, from Trello"],
                                            comments: comments, runner: runner)
        #expect(tasks.map(\.card) == ["GA-2", "GA-1"])
        #expect(tasks.map(\.title) == ["Cart screen", "Cart table, from Trello"])
        #expect(tasks.map(\.pr) == [URL(string: "https://github.com/acme/garden-app/pull/9"), URL(string: "https://github.com/acme/garden-app/pull/7")])
        #expect(tasks[0].commits == [SinglePRCommit(sha: "9aaaaaaaa", subject: "test: pr 9 (red)"), SinglePRCommit(sha: "9bbbbbbbb", subject: "feat: pr 9")])
        #expect(tasks[1].commits.map(\.subject) == ["test: pr 7 (red)", "feat: pr 7"])
        #expect(tasks.map(\.reviews) == [1, 2])
        #expect(tasks[0].verdict == "FAIL")
        #expect(tasks[1].verdict == "PASS, 1 finding fixed")
        // No recorded verdict: none is made up.
        let bare = try await singlePRTasks(for: garden(), repo: app, dispatcher: dispatcher(), titles: [:], runner: commitsByPR())
        #expect(bare.map(\.verdict) == [nil, nil])
        // Only the two task PRs were read, each in its own repo: no stage card, no other repo, no unfinished task.
        #expect(runner.commands.map { $0[3] }.sorted() == ["7", "9"])
        // The api repo gets only its own task.
        let apiTasks = try await singlePRTasks(for: garden(), repo: api, dispatcher: dispatcher(), titles: [:], runner: commitsByPR())
        #expect(apiTasks.map(\.card) == ["GA-3"])
        #expect(runner.commands.allSatisfy { $0.contains(app) })
        #expect(!runner.commands.contains { $0.contains("merge") })
    }

    @Test("S2 um repo de cada vez") func oneRepoAtATime() async throws {
        let sync = SinglePRSync()
        func burst(_ repos: [String]) async throws -> Int {
            let overlap = Overlap()
            try await withThrowingTaskGroup(of: Void.self) { group in
                for r in repos {
                    group.addTask {
                        try await sync.run(repo: r) {
                            await overlap.enter()
                            try await Task.sleep(for: .milliseconds(50))
                            await overlap.leave()
                        }
                    }
                }
                try await group.waitForAll()
            }
            return await overlap.most
        }
        #expect(try await burst([app, app, app]) == 1)
        #expect(try await burst([app, api]) == 2)
        // A failed work does not stop the next one on the same repo.
        struct Boom: Error {}
        await #expect(throws: Boom.self) { try await sync.run(repo: app) { throw Boom() } }
        #expect(try await sync.run(repo: app) { 7 } == 7)
    }

    @Test("S2 job na fila coberto por um mais novo não roda") func staleJobSkips() {
        var jobs = SinglePRJobs()
        let key = "d1|\(app)", other = "d1|\(api)"
        let first = jobs.start(key)
        #expect(!jobs.isStale(key, first))
        let second = jobs.start(key)
        #expect(jobs.isStale(key, first))
        #expect(!jobs.isStale(key, second))
        // Another repo, or another deliverable, has its own count.
        let elsewhere = jobs.start(other)
        #expect(!jobs.isStale(other, elsewhere))
        #expect(!jobs.isStale("d2|\(app)", 1))
    }

    @Test("S2 link do PR único guardado na entrega") func recordsLink() {
        var d = garden()
        let url = URL(string: "https://github.com/acme/garden-app/pull/42")!
        #expect(recordSinglePR(&d, repo: app, result: .success(url)) == nil)
        #expect(d.singlePRs == [app: url])
    }

    @Test("S2 PR aberto com corpo não atualizado guarda o link e mostra o erro") func bodyFailureKeepsNewLink() async {
        // No saved PR: gh finds none, opens one, then the body edit fails.
        let gh = FakeRunner { args in
            if args.starts(with: ["gh", "pr", "list"]) { return ok("[]") }
            if args.starts(with: ["gh", "repo", "view"]) { return ok(#"{"defaultBranchRef":{"name":"main"}}"#) }
            if args.starts(with: ["gh", "pr", "create"]) { return ok("https://github.com/acme/garden-app/pull/42\n") }
            if args.starts(with: ["gh", "pr", "edit"]) { return CommandResult(status: 1, out: "", err: "HTTP 502") }
            return ok(#"{"commits":[]}"#)
        }
        var d = garden()
        let result: Result<URL, Error>
        do { result = .success(try await singlePRSyncRepo(d, repo: app, branch: "feature/saved-cart", dispatcher: dispatcher(), titles: [:], runner: gh)) }
        catch { result = .failure(error) }
        // recordSinglePR itself never touches the link on a failure, this one included.
        var untouched = d
        #expect(recordSinglePR(&untouched, repo: app, result: result)?.contains("HTTP 502") == true)
        #expect(untouched.singlePRs.isEmpty)
        // Split into the opening (a success) and the body's failure, the link is kept and the error still reported.
        let steps = singlePRResults(result)
        #expect(steps.count == 2)
        #expect(recordSinglePR(&d, repo: app, result: steps[0]) == nil)
        #expect(recordSinglePR(&d, repo: app, result: steps[1])?.contains("HTTP 502") == true)
        #expect(d.singlePRs[app] == URL(string: "https://github.com/acme/garden-app/pull/42"))
    }

    @Test("S2 PR salvo é reusado e a primeira abertura usa a branch planejada") func savedPRAndPlannedBranch() async throws {
        // The feature was renamed after the cards were planned: the saved PR is edited, nothing is looked up by branch.
        var d = garden()
        d.feature = "Saved basket"
        d.singlePRs = [app: URL(string: "https://github.com/acme/garden-app/pull/42")!]
        let gh = commitsOr { _ in ok() }
        let url = try await singlePRSyncRepo(d, repo: app, branch: "feature/saved-cart", dispatcher: dispatcher(), titles: [:], runner: gh)
        #expect(url == URL(string: "https://github.com/acme/garden-app/pull/42"))
        #expect(!gh.commands.contains { $0.starts(with: ["gh", "pr", "list"]) || $0.starts(with: ["gh", "pr", "create"]) })
        #expect(gh.commands.contains { $0.starts(with: ["gh", "pr", "edit", "42"]) })
        // The first opening reads the branch from the cards' Base line.
        #expect(singlePRPlannedBranch(["Topic: Saved cart\nRepo: acme/garden-app\nBase: feature/saved-cart\n"]) == "feature/saved-cart")
        #expect(singlePRPlannedBranch(["Repo: acme/garden-app"]) == nil)
    }

    @Test("S2 card descartado não abre nem entra no PR") func droppedCardLeftOut() async throws {
        var d = garden()
        d.cards["GA-2"]?.stage = .dropped
        #expect(singlePRStep(for: d, doneCards: ["GA-2"], seen: [], repos: repos).isEmpty)
        let tasks = try await singlePRTasks(for: d, repo: app, dispatcher: dispatcher(), titles: [:], runner: commitsByPR())
        #expect(tasks.map(\.card) == ["GA-1"])
        // Only the cards in the body count as sent, so a discarded card brought back and finished still moves the PR.
        #expect(singlePRTaskCards(for: d, repo: app, dispatcher: dispatcher()) == ["GA-1"])
        #expect(singlePRTaskCards(for: garden(), repo: app, dispatcher: dispatcher()) == ["GA-2", "GA-1"])
    }

    @Test("S2 erro do gh vira problema sem perder o link") func errorKeepsLink() {
        var d = garden()
        let url = URL(string: "https://github.com/acme/garden-app/pull/42")!
        d.singlePRs = [app: url]
        let error = SinglePRError.gh(command: ["gh", "pr", "edit"], status: 1, message: "HTTP 502")
        let message = recordSinglePR(&d, repo: app, result: .failure(error))
        #expect(d.singlePRs == [app: url])
        #expect(message?.isEmpty == false)
        #expect(message?.contains(app) == true)
        #expect(message?.contains("HTTP 502") == true)
    }

    @Test("S5 modo desligado não toca no PR") func offDoesNothing() {
        for mode in [false, nil] as [Bool?] {
            #expect(singlePRStep(for: garden(single: mode), doneCards: ["GA-1", "GA-2", "GA-3"], seen: [], repos: repos).isEmpty)
        }
    }

    @Test("CF-277 SinglePRSync.xcstrings holds every coreText key of SinglePRGlue.swift") func coreKeysInCatalog() throws {
        let data = try Data(contentsOf: packageRoot.appendingPathComponent("Sources/CherryFlow/Resources/SinglePRSync.xcstrings"))
        #expect(catalogProblems(data).isEmpty)
        let strings = try #require((try JSONSerialization.jsonObject(with: data) as? [String: Any])?["strings"] as? [String: Any])
        let keys = sourceLiterals(try sourceLines("Sources/CherryCore/SinglePRGlue.swift"))
            .filter { $0.call == "coreText" && $0.argument == 0 && $0.label == nil }.map(\.text)
        #expect(!keys.isEmpty)
        for key in keys { #expect(strings[key] != nil, "\(key) is not in SinglePRSync.xcstrings") }
    }

    @Test("CF-277 the app glue is localized and never merges") func appGlue() throws {
        let lines = try sourceLines("Sources/CherryFlow/AppModel+SinglePR14.swift")
        #expect(unlocalizedLiterals(in: lines) == [])
        #expect(untranslatedSentences(in: lines, allow: "SinglePRSync") == [])
        let code = lines.joined(separator: "\n")
        #expect(code.contains("jobProblems[") && code.contains("recordSinglePR("))
        for file in ["Sources/CherryFlow/AppModel+SinglePR14.swift", "Sources/CherryCore/SinglePRGlue.swift"] {
            let text = try sourceLines(file).joined(separator: "\n")
            #expect(!text.contains("\"merge\"") && !text.contains("pr merge"), "\(file)")
        }
    }
}
