import Foundation
import Testing
@testable import CherryCore

// CF-414: when a delivery's prod stage card reaches Done in a project with release on, each repo that merged gets one
// release and one line on the prod card. No network: every `gh` call goes to a fake, and the agent answers from a script.

private let api = "acme/garden-api", app = "acme/garden-app"
private let since = ago(60)
private let rules = ProjectRulesBook(rules: ["Garden": ProjectRules(release: true, releaseSince: since)])
private let testLocks = FileManager.default.temporaryDirectory.appendingPathComponent("cherry-flow-delivery-release-tests")
private let start = "0000000000000000000000000000000000000001"
private let apiMerge = "1111111111111111111111111111111111111111"
private let appMerge = "2222222222222222222222222222222222222222"
private let apiPR = URL(string: "https://github.com/\(api)/pull/7")!
private let appPR = URL(string: "https://github.com/\(app)/pull/9")!

private func ok(_ out: String = "") -> CommandResult { CommandResult(status: 0, out: out, err: "") }
private func fail(_ err: String) -> CommandResult { CommandResult(status: 1, out: "", err: err) }

/// GitHub for several repos, each with a straight history `start` (released as v1.0.0) then its merge commit.
private final class FakeGitHub: CommandRunner, @unchecked Sendable {
    struct Repo { var history: [String]; var tags: [(String, String)] = [("v1.0.0", start)]; var releases = ["v1.0.0"] }
    var repos: [String: Repo] = [api: Repo(history: [start, apiMerge]), app: Repo(history: [start, appMerge])]
    var prs: [URL: String] = [apiPR: apiMerge, appPR: appMerge]
    /// Repos whose `gh release create` is refused.
    var refuse: Set<String> = []
    private(set) var commands: [[String]] = []
    private let lock = NSLock()
    func run(_ args: [String], in dir: URL) -> CommandResult { lock.withLock { answer(args) } }
    var creates: [[String]] { lock.withLock { commands.filter { $0.starts(with: ["gh", "release", "create"]) } } }

    private func answer(_ args: [String]) -> CommandResult {
        commands.append(args)
        if args.starts(with: ["gh", "pr", "view"]) {
            guard let sha = prs[URL(string: args[3])!] else { return fail("no such PR") }
            return ok(#"{"state":"MERGED","mergeCommit":{"oid":"\#(sha)"},"mergedAt":"\#(ISO8601DateFormatter().string(from: ago(10)))"}"#)
        }
        if args.starts(with: ["gh", "release"]), let i = args.firstIndex(of: "--repo"), let repo = repos[args[i + 1]] {
            let name = args[i + 1], tag = args[3]
            if args[2] == "create" {
                if refuse.contains(name) { return fail("HTTP 403: Resource not accessible by integration") }
                let target = args[args.firstIndex(of: "--target")! + 1]
                repos[name]!.tags.append((tag, target)); repos[name]!.releases.append(tag)
                return ok()
            }
            guard repo.releases.contains(tag) else { return fail("release not found") }
            return ok(#"{"url":"https://github.com/\#(name)/releases/tag/\#(tag)"}"#)
        }
        guard args.count > 2, args[0...1] == ["gh", "api"] else { return fail("unexpected: \(args.joined(separator: " "))") }
        let path = args[2].split(separator: "/").map(String.init)
        guard path.count >= 4, let repo = repos["\(path[1])/\(path[2])"] else { return fail("unexpected: \(args[2])") }
        switch path[3] {
        case "tags": return ok(repo.tags.map { "\($0.0) \($0.1)\n" }.joined())
        case "releases": return ok(#"{"tag_name":"\#(repo.releases.last!)"}"#)
        case "compare":
            let refs = path[4].split(separator: "?")[0].components(separatedBy: "...")
            let base = repo.tags.first { $0.0 == refs[0] }?.1 ?? refs[0]
            guard let b = repo.history.firstIndex(of: base), let h = repo.history.firstIndex(of: refs[1]) else { return fail("no such ref") }
            let items = (h > b ? Array(repo.history[(b + 1)...h]) : []).map { #"{"sha":"\#($0)","commit":{"message":"feat: garden beds"}}"# }
            return ok(#"[{"commits":[\#(items.joined(separator: ","))]}]"#)
        default: return fail("unexpected: \(args[2])")
        }
    }
}

/// The agent: one minor level for whichever commit it is shown.
private let agent: @Sendable (String) async throws -> String = { prompt in
    let sha = [apiMerge, appMerge].first { prompt.contains($0.prefix(7)) } ?? apiMerge
    return #"{"level":"minor","why":"Adds garden beds.","commits":["\#(sha.prefix(7))"]}"#
}

private func task(_ id: String, list: ListKind = .done, stage: StageKind? = nil, promote: Bool = false, repo: String? = nil, pr: URL? = nil,
                  after: [String] = ["CF-901"], since: Date? = nil) -> TaskItem {
    var t = TaskItem(id: id, shortLink: "s-\(id)", url: URL(string: "https://trello.com/c/s-\(id)")!, project: "Garden", title: "A card",
                     topic: "Beds", list: list, phase: nil, status: "Done", running: false, stuck: nil, since: since, lastActivity: nil, repo: repo, pr: pr)
    t.stage = stage; t.promote = promote; t.cardRepo = repo; t.dependsOn = promote ? after : []
    return t
}

/// Its local stage card of this round is CF-901; promote cards wait for it.
private func delivery(singlePR: Bool, promotes: [String] = []) -> Deliverable {
    var d = Deliverable(project: "Garden", feature: "Beds", name: "Garden beds")
    d.singlePR = singlePR
    d.stages = singlePR ? [Stage(kind: .dev, card: "dev"), Stage(kind: .prod, card: "prod")]
        : [Stage(kind: .local, card: "CF-901", round: 2), Stage(kind: .prod, card: "prod", round: 2)]
    d.history = [Stage(kind: .local, card: "CF-801", decided: .void), Stage(kind: .prod, card: "old-prod", decided: .void)]
    for p in promotes { d.cards[p] = SeenCard(title: p, shortLink: "s-\(p)", stage: .done, started: true) }
    return d
}

private let mergedNote = "Merged: \(api)#7@\(apiMerge)\nMerged: \(app)#9@\(appMerge)"

/// One refresh as the app runs it: every due job of the delivery, oldest merge first, each line commented on the prod card.
private func refresh(_ d: Deliverable, _ tasks: [TaskItem], gh: FakeGitHub, comments: inout [String: [TrelloComment]]) async -> [String] {
    var posted: [String] = []
    for job in orderReleaseJobs(dueDeliveryReleases(deliverable: d, tasks: tasks, comments: comments, rules: rules), runner: gh).run {
        if let line = await runReleaseJob(job, runner: gh, ask: agent, lockFolder: testLocks) {
            posted.append(line); comments[job.card, default: []].append(TrelloComment(at: noon, text: line))
        }
    }
    return posted
}

@Suite struct DeliveryReleaseTests {
    @Test("S4 single PR rollout: one job per Merged line, on the merge sha") func singlePR() throws {
        let d = delivery(singlePR: true)
        let comments = ["prod": [TrelloComment(at: ago(20), text: mergedNote)]]
        let jobs = dueDeliveryReleases(deliverable: d, tasks: [task("prod", stage: .prod)], comments: comments, rules: rules)
        #expect(jobs == [
            ReleaseJob(card: "prod", shortLink: "s-prod", project: "Garden", repo: api, pr: apiPR, releaseSince: since, mergeSha: apiMerge),
            ReleaseJob(card: "prod", shortLink: "s-prod", project: "Garden", repo: app, pr: appPR, releaseSince: since, mergeSha: appMerge),
        ])
        #expect(Set(jobs.map(\.key)).count == 2)
        // The kept stage note counts too, when the comment itself is gone.
        var kept = d
        kept.stages[1].note = mergedNote + "\nPinned: \(api)@\(apiMerge)"
        #expect(dueDeliveryReleases(deliverable: kept, tasks: [task("prod", stage: .prod)], comments: [:], rules: rules) == jobs)
        // Rule off, another project or a card that is not a prod stage card: nothing.
        let off = ProjectRulesBook(rules: ["Garden": ProjectRules(release: false, text: "commit in English")])
        #expect(dueDeliveryReleases(deliverable: d, tasks: [task("prod", stage: .prod)], comments: comments, rules: off).isEmpty)
        #expect(dueDeliveryReleases(deliverable: d, tasks: [task("prod", stage: .dev)], comments: comments, rules: rules).isEmpty)
    }

    @Test("a prod card with Merged: but outside Done makes no job; the same card in Done does") func onlyInDone() throws {
        let d = delivery(singlePR: true)
        let comments = ["prod": [TrelloComment(at: ago(20), text: mergedNote), TrelloComment(at: ago(5), text: "RESULT: STAGE READY")]]
        for list in [ListKind.needsYou, .verifying, .building, .toDo] {
            #expect(dueDeliveryReleases(deliverable: d, tasks: [task("prod", list: list, stage: .prod)], comments: comments, rules: rules).isEmpty)
        }
        #expect(dueDeliveryReleases(deliverable: d, tasks: [task("prod", list: .done, stage: .prod)], comments: comments, rules: rules).count == 2)
    }

    @Test("S4 promote rollout: one job per merged promote PR") func promotes() throws {
        let d = delivery(singlePR: false, promotes: ["p1", "p2"])
        let promotes = [task("p1", promote: true, repo: api, pr: apiPR), task("p2", promote: true, repo: app, pr: appPR)]
        // The promotes merged, but the prod stage has not reached Done: no job.
        for list in [ListKind.needsYou, .building] {
            #expect(dueDeliveryReleases(deliverable: d, tasks: promotes + [task("prod", list: list, stage: .prod)], comments: [:], rules: rules).isEmpty)
        }
        #expect(dueDeliveryReleases(deliverable: d, tasks: promotes, comments: [:], rules: rules).isEmpty)
        let jobs = dueDeliveryReleases(deliverable: d, tasks: promotes + [task("prod", stage: .prod)], comments: [:], rules: rules)
        #expect(jobs == [
            ReleaseJob(card: "prod", shortLink: "s-prod", project: "Garden", repo: api, pr: apiPR, releaseSince: since),
            ReleaseJob(card: "prod", shortLink: "s-prod", project: "Garden", repo: app, pr: appPR, releaseSince: since),
        ])
        // A promote not yet in Done, or with a PR outside its repo, makes no job.
        let notDone = [task("p1", list: .verifying, promote: true, repo: api, pr: apiPR), task("p2", promote: true, repo: app, pr: apiPR)]
        #expect(dueDeliveryReleases(deliverable: d, tasks: notDone + [task("prod", stage: .prod)], comments: [:], rules: rules).isEmpty)
        // A Merged: line counts only with a single PR.
        let merged = ["prod": [TrelloComment(at: ago(20), text: mergedNote)]]
        #expect(dueDeliveryReleases(deliverable: d, tasks: [task("prod", stage: .prod)], comments: merged, rules: rules).isEmpty)
    }

    @Test("S4 one repo failing does not stop the other") func oneFails() async throws {
        let gh = FakeGitHub()
        gh.refuse = [api]
        var comments = ["prod": [TrelloComment(at: ago(20), text: mergedNote)]]
        let tasks = [task("prod", stage: .prod)]
        let lines = await refresh(delivery(singlePR: true), tasks, gh: gh, comments: &comments)
        #expect(lines.count == 2)
        #expect(lines.filter { $0.hasPrefix("Released: ") }.count == 1 && lines.filter { $0.hasPrefix("Not released: ") }.count == 1)
        #expect(lines.contains("Not released: \(api): HTTP 403: Resource not accessible by integration"))
        #expect(lines.contains("Released: \(app)@v1.1.0 https://github.com/\(app)/releases/tag/v1.1.0"))
        #expect(gh.creates.map { $0[3] } == ["v1.1.0", "v1.1.0"])
        #expect(gh.creates.allSatisfy { $0[$0.firstIndex(of: "--target")! + 1] == ($0.contains(api) ? apiMerge : appMerge) })
        // Both attempts are spent: the next refresh asks nothing.
        #expect(await refresh(delivery(singlePR: true), tasks, gh: gh, comments: &comments).isEmpty)
    }

    @Test("S4 the second repo's release refused still leaves the first one released") func secondFails() async throws {
        let gh = FakeGitHub()
        gh.refuse = [app]
        var comments = ["prod": [TrelloComment(at: ago(20), text: mergedNote)]]
        let lines = await refresh(delivery(singlePR: true), [task("prod", stage: .prod)], gh: gh, comments: &comments)
        // The api job runs first (same merge time, listed first), the app one second.
        #expect(lines == ["Released: \(api)@v1.1.0 https://github.com/\(api)/releases/tag/v1.1.0",
                          "Not released: \(app): HTTP 403: Resource not accessible by integration"])
        #expect(gh.creates.count == 2)
    }

    @Test("after a restart only the promote cards of this round count, in either order") func restartedRound() throws {
        let d = delivery(singlePR: false, promotes: ["old", "new"])
        let oldPR = URL(string: "https://github.com/\(api)/pull/3")!
        let old = task("old", promote: true, repo: api, pr: oldPR, after: ["CF-801"], since: ago(3000))
        let new = task("new", promote: true, repo: api, pr: apiPR, after: ["CF-901"], since: ago(100))
        let prod = task("prod", stage: .prod)
        for order in [[old, new], [new, old]] {
            let jobs = dueDeliveryReleases(deliverable: d, tasks: order + [prod], comments: [:], rules: rules)
            #expect(jobs.map(\.pr) == [apiPR])
        }
        // Only the old round's promote in Done: nothing to release for this round yet.
        #expect(dueDeliveryReleases(deliverable: d, tasks: [old, prod], comments: [:], rules: rules).isEmpty)
        // The local card named by its short link counts too.
        var byLink = d
        byLink.cards["CF-901"] = SeenCard(title: "local", shortLink: "Lcl90100", stage: .done, started: true)
        let linked = task("new", promote: true, repo: api, pr: apiPR, after: ["Lcl90100"], since: ago(100))
        #expect(dueDeliveryReleases(deliverable: byLink, tasks: [old, linked, prod], comments: [:], rules: rules).map(\.pr) == [apiPR])
    }

    @Test("an abbreviated Merged: sha matches GitHub's full one and the release targets the full sha") func shortSha() async throws {
        let gh = FakeGitHub()
        let note = "Merged: \(api)#7@\(apiMerge.prefix(7))"
        var comments = ["prod": [TrelloComment(at: ago(20), text: note)]]
        let lines = await refresh(delivery(singlePR: true), [task("prod", stage: .prod)], gh: gh, comments: &comments)
        #expect(lines == ["Released: \(api)@v1.1.0 https://github.com/\(api)/releases/tag/v1.1.0"])
        #expect(gh.creates.first.map { $0[$0.firstIndex(of: "--target")! + 1] } == apiMerge)
    }

    @Test("Stage: takes its whole value, so prod-preview is no prod stage") func stageValue() throws {
        #expect(stageLine("Topic: Beds\nStage: prod\nRepo: \(api)") == .prod)
        #expect(stageLine("Stage: prod  \nRepo: \(api)") == .prod)
        #expect(stageLine("Stage: prod-preview\nRepo: \(api)") == nil)
        #expect(stageLine("Stage: production") == nil)
        let preview = buildSnapshot(trello: [TrelloList(name: "Done", cards: [card("pppp1111", "[Garden] Beds: preview", desc: "Topic: Beds\nStage: prod-preview")])],
                                    dispatcher: DispatcherData(), t3: nil, now: noon)
        #expect(preview.releaseCandidates.isEmpty)
        #expect(preview.tasks.first?.stage == nil)
        var t = task("prod", stage: nil)
        t.stage = stageLine("Stage: prod-preview")
        let comments = ["prod": [TrelloComment(at: ago(20), text: mergedNote)]]
        #expect(dueDeliveryReleases(deliverable: delivery(singlePR: true), tasks: [t], comments: comments, rules: rules).isEmpty)
    }

    @Test("the release rows read a prod card in Done or archived after its stage passed, by its saved id") func rowCards() throws {
        var shipped = delivery(singlePR: true)
        shipped.stages[1].note = mergedNote + "\nPinned: \(api)@\(apiMerge)"
        var waiting = delivery(singlePR: true)
        waiting.stages[1].card = "prod-2"
        var approved = delivery(singlePR: false)
        approved.stages[1].card = "prod-3"; approved.stages[1].decided = .approved
        // Archived (on no list) after it shipped: read by id, whatever the release rule says.
        #expect(deliveryReleaseCards([shipped], doneProd: [], onBoard: []) == ["prod"])
        #expect(deliveryReleaseCards([approved], doneProd: [], onBoard: []) == ["prod-3"])
        // In Done: read. Still in another list, or gone before its stage passed: not read.
        #expect(deliveryReleaseCards([waiting], doneProd: ["prod-2"], onBoard: ["prod-2"]) == ["prod-2"])
        #expect(deliveryReleaseCards([waiting], doneProd: [], onBoard: ["prod-2"]).isEmpty)
        #expect(deliveryReleaseCards([waiting], doneProd: [], onBoard: []).isEmpty)
        #expect(deliveryReleaseCards([shipped], doneProd: [], onBoard: ["prod"]).isEmpty)
        // Once read, its rows come from the comments alone.
        let released = "Released: \(api)@v1.1.0 https://github.com/\(api)/releases/tag/v1.1.0"
        #expect(deliveryReleaseRows(comments: [mergedNote, released]).map(\.repo) == [api])
    }

    @Test("an archived prod card whose card was counted done is read; counted in another list it is not") func rowCardsCounted() throws {
        var d = delivery(singlePR: true)
        d.stages[1].card = "prod-4"
        #expect(d.stages[1].decided == nil && (d.stages[1].note ?? "").isEmpty)
        d.cards["prod-4"] = SeenCard(title: "prod stage", shortLink: "s-prod-4", stage: .done, started: true)
        #expect(deliveryReleaseCards([d], doneProd: [], onBoard: []) == ["prod-4"])
        d.cards["prod-4"] = SeenCard(title: "prod stage", shortLink: "s-prod-4", stage: .needsYou, started: true)
        #expect(deliveryReleaseCards([d], doneProd: [], onBoard: []).isEmpty)
    }

    @Test("a repo already released is not asked again") func alreadyReleased() async throws {
        let d = delivery(singlePR: true)
        let released = "Released: \(api)@v1.1.0 https://github.com/\(api)/releases/tag/v1.1.0"
        var comments = ["prod": [TrelloComment(at: ago(20), text: mergedNote), TrelloComment(at: ago(5), text: released)]]
        let jobs = dueDeliveryReleases(deliverable: d, tasks: [task("prod", stage: .prod)], comments: comments, rules: rules)
        #expect(jobs.map(\.repo) == [app])
        let gh = FakeGitHub()
        #expect(await refresh(d, [task("prod", stage: .prod)], gh: gh, comments: &comments).count == 1)
        #expect(gh.commands.allSatisfy { !$0.joined(separator: " ").contains(api) })
        #expect(dueDeliveryReleases(deliverable: d, tasks: [task("prod", stage: .prod)], comments: comments, rules: rules).isEmpty)
    }

    @Test("a merge sha that GitHub does not confirm is not released") func shaMismatch() async throws {
        let gh = FakeGitHub()
        let other = "3333333333333333333333333333333333333333"
        let job = ReleaseJob(card: "prod", shortLink: "s-prod", project: "Garden", repo: api, pr: apiPR, releaseSince: since, mergeSha: other)
        let line = await runReleaseJob(job, runner: gh, ask: agent, lockFolder: testLocks)
        #expect(line == "Not released: \(api): GitHub's merge commit \(apiMerge) is not \(other) from the Merged: line")
        #expect(gh.creates.isEmpty)
    }

    @Test("S4 deliverable view lists Released links and Not released reasons") func rows() throws {
        let comments = [mergedNote,
                        "Released: \(app)@v1.1.0 https://github.com/\(app)/releases/tag/v1.1.0",
                        "Not released: \(api): HTTP 403: Resource not accessible by integration",
                        "Released: \(app)@v9.9.9 https://github.com/\(app)/releases/tag/v9.9.9"]
        let rows = deliveryReleaseRows(comments: comments)
        #expect(rows == [
            DeliveryReleaseRow(repo: app, text: "Release v1.1.0", url: URL(string: "https://github.com/\(app)/releases/tag/v1.1.0")),
            DeliveryReleaseRow(repo: api, text: "Not released: HTTP 403: Resource not accessible by integration", url: nil),
        ])
        #expect(rows.map(\.released) == [true, false])
        #expect(deliveryReleaseRows(comments: [mergedNote]).isEmpty)
        // In pt-BR, through the ProjectRules catalog; the reason stays as the card has it.
        let pt = try catalogHook("pt-BR")
        let ptRows = withCoreText(pt) { deliveryReleaseRows(comments: comments) }
        #expect(ptRows.map(\.text) == ["Release v1.1.0", "Sem release: HTTP 403: Resource not accessible by integration"])
    }

    @Test("the board reads Stage: and Promote: and keeps old Done prod and promote cards for the release") func board() throws {
        let cards = [card("aaaa1111", "[Garden] Beds: prod stage", desc: "Topic: Beds\nStage: prod\nRepo: \(api)", active: ago(30 * 1440)),
                     card("bbbb2222", "[Garden] Beds: promote", desc: "Topic: Beds\nRepo: \(app)\nPromote: feature/beds", active: ago(30 * 1440)),
                     card("cccc3333", "[Garden] Beds: dev stage", desc: "Topic: Beds\nStage: dev\nRepo: \(api)", active: ago(30 * 1440))]
        let state = CardState(shortLink: "bbbb2222", repo: app, phase: .done, phaseAt: ago(30 * 1440), doneAt: ago(30 * 1440), pr: appPR)
        let snapshot = buildSnapshot(trello: [TrelloList(name: "Done", cards: cards)], dispatcher: DispatcherData(cards: ["id-bbbb2222": state]),
                                     t3: nil, now: noon)
        let found = Dictionary(uniqueKeysWithValues: snapshot.releaseCandidates.map { ($0.shortLink, $0) })
        #expect(Set(found.keys) == ["aaaa1111", "bbbb2222"])
        #expect(found["aaaa1111"]?.stage == .prod && found["aaaa1111"]?.promote == false && found["aaaa1111"]?.standalone == false)
        #expect(found["bbbb2222"]?.promote == true && found["bbbb2222"]?.pr == appPR && found["bbbb2222"]?.topic == "Beds")
        // Not a standalone card, so no standalone job comes from them.
        #expect(dueStandaloneReleases(tasks: snapshot.releaseCandidates, rules: rules, comments: [:]).isEmpty)
    }

    @Test("CF-414 the release box text is in ProjectRules and DeliverablesView stays localized") func localized() throws {
        let strings = try #require(try catalogStrings()["ProjectRules"])
        for key in ["Release %@", "Not released: %@"] { #expect(strings[key] != nil, "\(key)") }
        let lines = try sourceLines("Sources/CherryFlow/DeliverablesView.swift")
        #expect(unlocalizedLiterals(in: lines) == [])
        #expect(untranslatedSentences(in: lines, allow: "Deliverables") == [])
    }
}
