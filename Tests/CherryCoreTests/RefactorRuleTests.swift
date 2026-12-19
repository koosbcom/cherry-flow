import Foundation
import Testing
@testable import CherryCore

// CF-468: which finished deliveries get a refactor card, once only. Every sample is invented.

private let since = ago(60)
private let repoA = "acme/garden-app", repoB = "acme/garden-api"
private let rules = ProjectRulesBook(rules: ["Garden": ProjectRules(refactor: true, refactorSince: since)])

private func pr(_ repo: String, _ n: Int) -> URL { URL(string: "https://github.com/\(repo)/pull/\(n)")! }

private func task(_ id: String, list: ListKind = .done, repo: String? = repoA, pr: URL? = nil, stage: StageKind? = nil,
                  refactorOf: String? = nil) -> TaskItem {
    var t = TaskItem(id: id, shortLink: "s-\(id)", url: URL(string: "https://trello.com/c/s-\(id)")!, project: "Garden", title: "A task",
                     topic: "Alerts", list: list, phase: nil, status: "Done", running: false, stuck: nil, since: nil, lastActivity: nil, repo: repo, pr: pr)
    t.cardRepo = repo; t.stage = stage; t.refactorOf = refactorOf
    return t
}

private func seen(_ id: String, _ stage: CardStage = .done) -> SeenCard { SeenCard(title: "A task", shortLink: "s-\(id)", stage: stage, started: true) }

/// A delivery planned well before the rule was on, with one build card and a prod stage card.
private func delivery(_ id: String = "D1", prod: Bool = true, cards: [String: SeenCard]? = nil) -> Deliverable {
    var d = Deliverable(id: id, project: "Garden", feature: "Alerts", name: "Alerts by mail")
    d.plannedAt = ago(600)
    d.cards = cards ?? ["c1": seen("c1"), "prod": seen("prod")]
    if prod { d.stages = [Stage(kind: .local, card: "local", decided: .approved), Stage(kind: .prod, card: "prod")] }
    return d
}

private func state(_ id: String, doneAt: Date?, repo: String? = repoA, pr: URL? = nil) -> CardState {
    CardState(shortLink: "s-\(id)", repo: repo, phase: .done, doneAt: doneAt, pr: pr)
}

private let board = [task("c1", pr: pr(repoA, 7)), task("prod", repo: nil, stage: .prod)]
private func dispatcher(prodDone: Date?) -> DispatcherData {
    DispatcherData(cards: ["c1": state("c1", doneAt: ago(300), pr: pr(repoA, 7)), "prod": state("prod", doneAt: prodDone, repo: nil)])
}

@Suite struct RefactorRuleTests {
    @Test("S3 delivery planned before refactorSince whose prod card reaches Done after it gets one job") func finishedAfter() throws {
        var ledger = RefactorLedger()
        let jobs = dueRefactors(deliverables: [delivery()], tasks: board, dispatcher: dispatcher(prodDone: ago(10)), rules: rules, ledger: &ledger, now: noon)
        #expect(jobs == [RefactorJob(project: "Garden", deliverable: "D1", feature: "Alerts", repo: repoA, finishedAt: ago(10))])
        #expect(jobs.first?.key == "Garden\nD1")
    }

    @Test("S3 delivery finished before refactorSince gets no job") func finishedBefore() {
        var ledger = RefactorLedger()
        #expect(dueRefactors(deliverables: [delivery()], tasks: board, dispatcher: dispatcher(prodDone: ago(120)), rules: rules, ledger: &ledger, now: noon).isEmpty)
    }

    @Test("S3 refactor off, or prod card not in Done, gives no job") func notDue() {
        var ledger = RefactorLedger()
        let off = ProjectRulesBook(rules: ["Garden": ProjectRules(refactor: false)])
        #expect(dueRefactors(deliverables: [delivery()], tasks: board, dispatcher: dispatcher(prodDone: ago(10)), rules: off, ledger: &ledger, now: noon).isEmpty)
        let waiting = [task("c1", pr: pr(repoA, 7)), task("prod", list: .needsYou, repo: nil, stage: .prod)]
        var d = delivery(); d.cards["prod"] = seen("prod", .needsYou)
        #expect(dueRefactors(deliverables: [d], tasks: waiting, dispatcher: dispatcher(prodDone: nil), rules: rules, ledger: &ledger, now: noon).isEmpty)
        #expect(ledger.entries.isEmpty)
    }

    @Test("S3 a startedAt in the ledger or a Refactor of card on the board means no job") func once() {
        var started = RefactorLedger()
        started[project: "Garden", deliverable: "D1"] = RefactorLedger.Entry(startedAt: ago(5))
        #expect(dueRefactors(deliverables: [delivery()], tasks: board, dispatcher: dispatcher(prodDone: ago(10)), rules: rules, ledger: &started, now: noon).isEmpty)

        var empty = RefactorLedger()
        let withCard = board + [task("r1", list: .toDo, refactorOf: "D1")]
        #expect(dueRefactors(deliverables: [delivery()], tasks: withCard, dispatcher: dispatcher(prodDone: ago(10)), rules: rules, ledger: &empty, now: noon).isEmpty)
        // A card refactoring another delivery does not block this one.
        let other = board + [task("r2", list: .toDo, refactorOf: "D9")]
        #expect(dueRefactors(deliverables: [delivery()], tasks: other, dispatcher: dispatcher(prodDone: ago(10)), rules: rules, ledger: &empty, now: noon).count == 1)
    }

    @Test("S3 a refactor card in Done makes no job") func refactorCardDone() {
        var ledger = RefactorLedger()
        // A delivery made only of a refactor card never finishes.
        let alone = delivery("D2", prod: false, cards: ["r1": seen("r1")])
        let tasks = [task("r1", pr: pr(repoA, 9), refactorOf: "D1")]
        let data = DispatcherData(cards: ["r1": state("r1", doneAt: ago(5), pr: pr(repoA, 9))])
        #expect(dueRefactors(deliverables: [alone], tasks: tasks, dispatcher: data, rules: rules, ledger: &ledger, now: noon).isEmpty)
        // A refactor card in Done does not finish a delivery whose own card still waits.
        let open = delivery("D3", prod: false, cards: ["c1": seen("c1", .moving), "r1": seen("r1")])
        let openTasks = [task("c1", list: .toDo), task("r1", pr: pr(repoA, 9), refactorOf: "D3")]
        #expect(deliveryFinishedAt(deliverable: open, tasks: openTasks, dispatcher: data, ledger: &ledger, now: noon) == nil)
        #expect(ledger.entries.isEmpty)
    }

    @Test("S3 a delivery that merged in two repos gets two jobs") func twoRepos() {
        var ledger = RefactorLedger()
        var d = delivery(); d.cards["c2"] = seen("c2"); d.cards["c3"] = seen("c3")
        let tasks = board + [task("c2", repo: repoB, pr: pr(repoB, 3)), task("c3", repo: "ACME/Garden-App", pr: pr("ACME/Garden-App", 8))]
        let jobs = dueRefactors(deliverables: [d], tasks: tasks, dispatcher: dispatcher(prodDone: ago(10)), rules: rules, ledger: &ledger, now: noon)
        #expect(jobs.map(\.repo).sorted() == [repoB, repoA].sorted())
        #expect(Set(jobs.map(\.key)) == ["Garden\nD1"])
    }

    @Test("S3 without doneAt the first refresh records finishedSeenAt and the job uses it") func seenAt() {
        var ledger = RefactorLedger()
        let first = dueRefactors(deliverables: [delivery()], tasks: board, dispatcher: dispatcher(prodDone: nil), rules: rules, ledger: &ledger, now: ago(2))
        #expect(ledger[project: "Garden", deliverable: "D1"]?.finishedSeenAt == ago(2))
        #expect(first.map(\.finishedAt) == [ago(2)])
        // A later refresh keeps the first date.
        let again = dueRefactors(deliverables: [delivery()], tasks: board, dispatcher: dispatcher(prodDone: nil), rules: rules, ledger: &ledger, now: noon)
        #expect(again.map(\.finishedAt) == [ago(2)])
        #expect(ledger[project: "Garden", deliverable: "D1"]?.finishedSeenAt == ago(2))
    }

    @Test("S3 without a prod stage the delivery ends with its last card in Done") func noProdStage() {
        var ledger = RefactorLedger()
        let d = delivery(prod: false, cards: ["c1": seen("c1"), "c2": seen("c2")])
        let tasks = [task("c1", pr: pr(repoA, 7)), task("c2", pr: pr(repoA, 8))]
        let data = DispatcherData(cards: ["c1": state("c1", doneAt: ago(30), pr: pr(repoA, 7)), "c2": state("c2", doneAt: ago(20), pr: pr(repoA, 8))])
        #expect(deliveryFinishedAt(deliverable: d, tasks: tasks, dispatcher: data, ledger: &ledger, now: noon) == ago(20))
        #expect(dueRefactors(deliverables: [d], tasks: tasks, dispatcher: data, rules: rules, ledger: &ledger, now: noon).map(\.finishedAt) == [ago(20)])
        // A skipped prod stage counts as none.
        var skipped = d; skipped.stages = [Stage(kind: .prod, card: "prod", decided: .skipped)]
        #expect(deliveryFinishedAt(deliverable: skipped, tasks: tasks, dispatcher: data, ledger: &ledger, now: noon) == ago(20))
        // One card still open: not finished.
        let open = [task("c1", pr: pr(repoA, 7)), task("c2", list: .ready)]
        #expect(deliveryFinishedAt(deliverable: d, tasks: open, dispatcher: data, ledger: &ledger, now: noon) == nil)
        // One card without doneAt: the ledger's first sighting.
        let partial = DispatcherData(cards: ["c1": state("c1", doneAt: ago(30))])
        var fresh = RefactorLedger()
        #expect(deliveryFinishedAt(deliverable: d, tasks: tasks, dispatcher: partial, ledger: &fresh, now: ago(1)) == ago(1))
        #expect(fresh[project: "Garden", deliverable: "D1"]?.finishedSeenAt == ago(1))
    }

    @Test("S3 a Refactor of line marks a refactor card") func marker() {
        #expect(isRefactorCard(desc: "Topic: Alerts\nRefactor of: D1\nRepo: acme/garden-app"))
        #expect(refactorOfLine("Topic: Alerts\nRefactor of:  D1 \nRepo: acme/garden-app") == "D1")
        #expect(!isRefactorCard(desc: "Topic: Alerts\nRepo: acme/garden-app\n\nNo refactor of: anything here"))
        let list = TrelloList(name: "To Do", cards: [card("r1", "[Garden] Refactor", desc: "Refactor of: D1\nRepo: acme/garden-app")])
        let snap = buildSnapshot(trello: [list], dispatcher: DispatcherData(), t3: nil, now: noon)
        #expect(snap.tasks.first?.refactorOf == "D1")
    }

    @Test("S3 the ledger survives a save and a load, and a missing file is empty") func ledgerFile() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("refactor-\(UUID().uuidString)/refactor-cards.json")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        #expect(RefactorLedger.load(url: url) == RefactorLedger())
        var ledger = RefactorLedger()
        ledger[project: "Garden", deliverable: "D1"] = RefactorLedger.Entry(finishedSeenAt: ago(9), startedAt: ago(3), card: "CF-1")
        try ledger.save(url: url)
        #expect(RefactorLedger.load(url: url) == ledger)
        #expect(refactorLedgerURL(home: URL(fileURLWithPath: "/Users/x")).path == "/Users/x/Library/Application Support/Cherry Flow/refactor-cards.json")
    }

    @Test("S3 a skipped entry in the ledger means no job") func skipped() {
        var ledger = RefactorLedger()
        ledger[project: "Garden", deliverable: "D1"] = RefactorLedger.Entry(skipped: "no files")
        #expect(dueRefactors(deliverables: [delivery()], tasks: board, dispatcher: dispatcher(prodDone: ago(10)), rules: rules, ledger: &ledger, now: noon).isEmpty)
    }

    // CF-470: the refactor card itself.

    @Test("S3 refactorFiles joins the files of every PR without repeating, one gh call per PR") func files() {
        let runner = GhRunner(["7": filesJSON(["Sources/A.swift", "Sources/B.swift"]), "8": filesJSON(["Sources/B.swift", "Tests/ATests.swift"])])
        let files = refactorFiles(repo: repoA, prs: [7, 8, 9], runner: runner)
        #expect(files == ["Sources/A.swift", "Sources/B.swift", "Tests/ATests.swift"])
        #expect(runner.commands == [7, 8, 9].map { ["gh", "pr", "view", "\($0)", "--repo", repoA, "--json", "files"] })
    }

    @Test("S3 refactorFiles is empty when no PR could be read") func noFiles() {
        let runner = GhRunner(["7": CommandResult(status: 0, out: "not json", err: ""), "8": filesJSON([])])
        #expect(refactorFiles(repo: repoA, prs: [7, 8, 9], runner: runner).isEmpty)
        #expect(refactorFiles(repo: repoA, prs: [], runner: runner).isEmpty)
    }

    @Test("S3 refactorPRs lists the delivery's merged PRs in the job's repo, Merged: lines included") func prs() {
        var d = delivery(); d.cards["c2"] = seen("c2"); d.cards["c3"] = seen("c3")
        let tasks = board + [task("c2", repo: repoB, pr: pr(repoB, 3)), task("c3", repo: "ACME/Garden-App", pr: pr("ACME/Garden-App", 8))]
        let job = RefactorJob(project: "Garden", deliverable: "D1", feature: "Alerts", repo: repoA, finishedAt: ago(10))
        #expect(refactorPRs(job: job, deliverable: d, tasks: tasks, dispatcher: dispatcher(prodDone: ago(10))) == [7, 8])
        var single = delivery(); single.singlePR = true
        var prod = Stage(kind: .prod, card: "prod"); prod.note = "Merged: \(repoA)#12@\(String(repeating: "a", count: 40))"
        single.stages = [prod]
        #expect(refactorPRs(job: job, deliverable: single, tasks: board, dispatcher: dispatcher(prodDone: ago(10))) == [7, 12])
    }

    @Test("S3 the card desc has Refactor of, the repo's Repo line and only the given files") func desc() {
        let files = ["Sources/A.swift", "Sources/B.swift"]
        let desc = refactorCardDesc(project: "Garden", repo: repoA, deliverable: "D1", files: files)
        #expect(refactorOfLine(desc) == "D1")
        #expect(isRefactorCard(desc: desc))
        #expect(repoLine(desc) == repoA)
        #expect(pathFiles(desc) == files)
        #expect(!desc.contains("Topic:"))
        #expect(isStandaloneCard(desc: desc))
        #expect(desc.contains("any change outside the list is refused"))
        let title = refactorCardTitle(project: "Garden", feature: "Alerts", repo: repoA)
        #expect(title.hasPrefix("[Garden] "))
        #expect(toDoProblems(title: title, desc: desc, new: true) { _ in true } == nil)
    }

    @Test("S3 with 500 files the desc fits in 8,000 characters and says how many were cut") func manyFiles() {
        let files = (1...500).map { "Sources/Module\($0)/Feature\($0)/File\($0).swift" }
        let desc = refactorCardDesc(project: "Garden", repo: repoA, deliverable: "D1", files: files)
        #expect(desc.utf16.count <= 8_000)
        let listed = pathFiles(desc)
        let cut = files.count - listed.count
        #expect(cut > 0 && listed == Array(files.prefix(listed.count)))
        #expect(desc.contains("+\(cut) files"))
        #expect(toDoProblems(title: "[Garden] Refactor", desc: desc, new: true) { _ in true } == nil)
    }

    @Test("every English sentence in RefactorRule.swift is in RefactorRule.txt with a reason") func machineRead() throws {
        let file = packageRoot.appendingPathComponent("Tests/CherryCoreTests/Fixtures/machine-read/RefactorRule.txt")
        #expect(parseMachineRead(try String(contentsOf: file, encoding: .utf8)).missingReason == [])
        let bare = untranslatedSentences(in: try sourceLines("Sources/CherryCore/RefactorRule.swift"), allow: "RefactorRule")
        #expect(bare == [], "\(bare)")
    }
}

/// The files on the desc's `Path:` line, the `+N files` note left out.
private func pathFiles(_ desc: String) -> [String] {
    guard let line = desc.firstMatch(of: /(?m)Path:[ \t]*(.+)$/)?.1 else { return [] }
    return line.components(separatedBy: ", ").filter { !$0.hasPrefix("+") }
}

private func filesJSON(_ paths: [String]) -> CommandResult {
    let files = paths.map { #"{"path":"\#($0)","additions":1,"deletions":0}"# }.joined(separator: ",")
    return CommandResult(status: 0, out: #"{"files":[\#(files)]}"#, err: "")
}

/// Answers `gh pr view <n>` from a table; any other PR fails as gh does.
private final class GhRunner: CommandRunner, @unchecked Sendable {
    var commands: [[String]] = []
    let answers: [String: CommandResult]
    init(_ answers: [String: CommandResult]) { self.answers = answers }
    func run(_ args: [String], in dir: URL) -> CommandResult {
        commands.append(args)
        return answers[args.count > 3 ? args[3] : ""] ?? CommandResult(status: 1, out: "", err: "GraphQL: Could not resolve to a PullRequest")
    }
}
