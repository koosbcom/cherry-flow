import Foundation
import Testing
@testable import CherryCore

// Step 13 (2026-12-14): the iPad deliverable closed on a bare `approve` typed on its prod card, after a "pins differ" stop was
// overridden, and once accepted its page no longer said how to open it. Approving, rejecting and closing happen on the
// deliverable page; a passed stage keeps its note; prod needs its pins; "pins differ" is his choice there.

private let settings = ProjectSettings(stages: [.local, .prod], prodName: "production")
private let scenarios = [AcceptanceScenario(id: "S1", text: "Same as the Mac: move and comment")]
private let prodNote = """
Builder | Link: Cherry Flow on the iPad
Needs: Tailscale on, on the Mac and the iPad
Steps: 1. Run `open -a "Cherry Flow"` on the Mac 2. Open Cherry Flow on the iPad
Pinned: acme/cherry-flow@0123456789abcdef0123456789abcdef01234567
Try: S1: move a card
Expect: S1: it moves on the Mac too
Proof: S1: none (no capture)
Rollback: acme/cherry-flow@aaaaaaa
"""
private let localNote = "Builder | Link: http://localhost:47821\nSteps: 1. `swift run cherry-flow --sample`\nPinned: acme/cherry-flow@bbbbbbb"

/// Local CF-14 and prod CF-16, dev off.
private func book() -> DeliverableBook {
    var choices = defaultStageChoices(settings)
    choices[1] = StageChoice(kind: .dev, on: false, reason: "not chosen")
    let draft = DeliverableDraft(feature: "iPad", name: "Cherry Flow for iPad", promise: "All three", scenarios: scenarios, steps: "Tailscale on Mac and iPad", stages: choices)
    let d = Deliverable(draft: draft, project: "Cherry Flow", rollout: nil, estimate: nil, at: noon, stageCards: [.local: "CF-14", .prod: "CF-16"], settings: settings)
    var b = DeliverableBook(); _ = b.save(d, board: [], dispatcher: DispatcherData()); return b
}
private func board(_ stages: [String: CardStage]) -> [FeatureCard] {
    stages.sorted { $0.key < $1.key }.map { id, s in
        FeatureCard(id: id, project: "Cherry Flow", feature: "iPad", seen: SeenCard(title: id, shortLink: id, stage: s, started: s != .resting))
    }
}
private func dispatcher(_ cards: [String: (Phase, String?)]) -> DispatcherData {
    DispatcherData(cards: Dictionary(uniqueKeysWithValues: cards.map { id, s in (id, CardState(shortLink: id, phase: s.0, resumeTo: s.1)) }))
}
private let pinsAsk = """
Dispatcher | Sergio ask: Prod would ship code you didn't approve.
Approved: acme/cherry-flow@1111111111111111111111111111111111111111
Would ship: acme/cherry-flow@2222222222222222222222222222222222222222
Nothing was deployed.
Choose in Cherry Flow ▸ Deliverables: test it again from local, or ship it anyway with a reason.
"""

@Suite struct ShippedTests {
    // MARK: How to open it

    @Test("a passed stage keeps its note, and How to open it shows prod first, then the earlier stages") func keepsNotes() {
        var b = book()
        _ = b.look(board(["CF-14": .done, "CF-16": .done]), dispatcher: DispatcherData())
        b.keepNote(b.deliverables[0].id, card: "CF-16", text: prodNote)
        b.keepNote(b.deliverables[0].id, card: "CF-14", text: localNote)
        let open = b.deliverables[0].howToOpen
        #expect(open.map(\.stage.kind) == [.prod, .local])
        #expect(open[0].note.link == "Cherry Flow on the iPad")
        #expect(open[0].note.needs == ["Tailscale on, on the Mac and the iPad"])
        #expect(open[0].note.steps.count == 2)
        #expect(open[0].note.pins == ["acme/cherry-flow@0123456789abcdef0123456789abcdef01234567"])
        #expect(open[0].approvedOnCard)
    }

    @Test("a note is kept once: a later text for the same stage does not replace it") func keepsFirstNote() {
        var b = book()
        _ = b.look(board(["CF-14": .done, "CF-16": .done]), dispatcher: DispatcherData())
        let id = b.deliverables[0].id
        b.keepNote(id, card: "CF-16", text: prodNote)
        b.keepNote(id, card: "CF-16", text: "Builder | Link: somewhere else\nPinned: acme/cherry-flow@ccccccc")
        #expect(b.deliverables[0].howToOpen.first?.note.link == "Cherry Flow on the iPad")
    }

    @Test("a stage not passed, or a text that is no stage note, keeps nothing") func keepsOnlyPassed() {
        var b = book()
        _ = b.look(board(["CF-14": .done, "CF-16": .needsYou]), dispatcher: dispatcher(["CF-16": (.asking, "stage")]))
        let id = b.deliverables[0].id
        b.keepNote(id, card: "CF-16", text: prodNote)
        b.keepNote(id, card: "CF-14", text: "Dispatcher | Got Sergio's answer; resuming building.")
        #expect(b.deliverables[0].howToOpen.isEmpty)
        #expect(b.deliverables[0].stagesWithoutNote == ["CF-14"])
    }

    @Test("approving in the app keeps the note it showed") func approveKeepsNote() {
        var b = book()
        _ = b.look(board(["CF-14": .done, "CF-16": .needsYou]), dispatcher: dispatcher(["CF-16": (.asking, "stage")]))
        let id = b.deliverables[0].id
        b.approveStage(id, pins: ["acme/cherry-flow@0123456"], link: nil, now: noon, note: prodNote)
        let d = b.deliverables[0]
        #expect(d.acceptedAt == noon)
        #expect(d.howToOpen.first?.stage.kind == .prod)
        #expect(d.howToOpen.first?.approvedOnCard == false)
    }

    @Test("the pins line names what each stage runs, or says they were not recorded") func pinsWords() {
        var b = book()
        _ = b.look(board(["CF-14": .done, "CF-16": .done]), dispatcher: DispatcherData())
        b.keepNote(b.deliverables[0].id, card: "CF-16", text: "Builder | Link: x")
        #expect(b.deliverables[0].howToOpen[0].pinsLine == "Pins not recorded: approved on its card")
        var c = book()
        _ = c.look(board(["CF-14": .done, "CF-16": .needsYou]), dispatcher: dispatcher(["CF-16": (.asking, "stage")]))
        c.approveStage(c.deliverables[0].id, pins: ["acme/cherry-flow@0123456789abcdef"], link: nil, now: noon, note: prodNote)
        #expect(c.deliverables[0].howToOpen[0].pinsLine == "Runs cherry-flow@0123456")
    }

    // MARK: Shipped

    @Test("an accepted deliverable is shipped; the accepted line names prod's pins, or says they were not recorded") func shippedLine() {
        var b = book()
        _ = b.look(board(["CF-14": .done, "CF-16": .done]), dispatcher: DispatcherData())
        let d = b.deliverables[0]
        #expect(d.status == .accepted && d.shipped)
        #expect(acceptedText(d) == "production at pins not recorded (approved on its card)")
        var c = book()
        _ = c.look(board(["CF-14": .done, "CF-16": .needsYou]), dispatcher: dispatcher(["CF-16": (.asking, "stage")]))
        c.approveStage(c.deliverables[0].id, pins: ["acme/cherry-flow@0123456789abcdef"], link: nil, now: noon, note: prodNote)
        #expect(acceptedText(c.deliverables[0]) == "production at cherry-flow@0123456")
    }

    @Test("the accept event writes one line in the decisions log") func acceptEventLine() {
        var c = book()
        _ = c.look(board(["CF-14": .done, "CF-16": .needsYou]), dispatcher: dispatcher(["CF-16": (.asking, "stage")]))
        c.approveStage(c.deliverables[0].id, pins: ["acme/cherry-flow@0123456789abcdef"], link: nil, now: noon, note: prodNote)
        let e = acceptEvent(c.deliverables[0], at: noon)
        #expect(e.id == "accept/\(c.deliverables[0].id)/1")
        guard case .log(let line, _) = e.changes.first else { Issue.record("no log line"); return }
        #expect(line.contains("deliverable accepted"))
        #expect(line.contains("production at cherry-flow@0123456"))
    }

    // MARK: Prod needs pins

    @Test("prod is never approved without pins; local and dev may be") func prodNeedsPins() {
        #expect(prodApprovalProblem(.prod, pins: []) != nil)
        #expect(prodApprovalProblem(.prod, pins: ["acme/cherry-flow@0123456"]) == nil)
        #expect(prodApprovalProblem(.local, pins: []) == nil)
        #expect(prodApprovalProblem(.dev, pins: []) == nil)
    }

    // MARK: Pins differ

    @Test("the dispatcher's pins question is read into what was approved and what would ship") func readsPinsAsk() {
        let p = pinsDifferIn(["Builder | Link: x", pinsAsk, "Dispatcher | Got Sergio's answer"])
        #expect(p?.approved == ["acme/cherry-flow@1111111111111111111111111111111111111111"])
        #expect(p?.would == ["acme/cherry-flow@2222222222222222222222222222222222222222"])
        #expect(p?.blocked == true)
        #expect(p.map(compareLinks)?.first?.url.absoluteString == "https://github.com/acme/cherry-flow/compare/1111111111111111111111111111111111111111...2222222222222222222222222222222222222222")
        #expect(pinsDifferIn(["Builder | Link: x"]) == nil)
    }

    @Test("a stage card asking about pins is stuck on pins, not a question or a test") func pinsTrouble() {
        var b = book()
        _ = b.look(board(["CF-14": .done, "CF-16": .needsYou]), dispatcher: dispatcher(["CF-16": (.asking, "pins")]))
        let d = b.deliverables[0]
        #expect(d.awaiting == nil)
        #expect(d.stuck?.stage.kind == .prod && d.stuck?.trouble == .pinsDiffer)
        #expect(d.hints.contains("The production stage would ship code you didn't approve. Choose below."))
        #expect(b.waitingStage(card: "CF-16")?.id == d.id)
    }

    @Test("his two answers are written the way the dispatcher reads them") func pinsAnswers() {
        #expect(shipAnywayAnswer(reason: "only a README\ncommit", pins: ["a/b@1234567"]) == "ship anyway: only a README commit\nShip pins:\na/b@1234567")
        #expect(testAgainAnswer == "reject: pins differ, test it again from local")
    }

    @Test("ship anyway is kept on the stage with its reason") func shipAnywayKept() {
        var b = book()
        _ = b.look(board(["CF-14": .done, "CF-16": .needsYou]), dispatcher: dispatcher(["CF-16": (.asking, "pins")]))
        let id = b.deliverables[0].id
        b.shipAnyway(id, reason: "README only", pins: ["a/b@1234567"], now: noon)
        #expect(b.deliverables[0].stages[2].shipReason == "README only")
        #expect(b.deliverables[0].stages[2].shipPins == ["a/b@1234567"])
    }

    @Test("testing again from local makes fresh stage cards that wait on nothing") func againCards() {
        var b = book()
        _ = b.look(board(["CF-14": .done, "CF-16": .needsYou]), dispatcher: dispatcher(["CF-16": (.asking, "pins")]))
        let cards = restartCards(b.deliverables[0], fix: nil, project: "Cherry Flow", settings: settings, repos: ["acme/cherry-flow"], main: "acme/cherry-flow")
        #expect(cards.compactMap(\.stage) == [.local, .prod])
        #expect(cards.first?.desc.contains("Depends on: none") == true)
    }

    // MARK: Waiting stages lead to the deliverable

    @Test("a stage card waiting for his approval is found from its card id; other cards are not") func waitingStage() {
        var b = book()
        _ = b.look(board(["CF-14": .done, "CF-16": .needsYou]), dispatcher: dispatcher(["CF-16": (.asking, "stage")]))
        #expect(b.waitingStage(card: "CF-16")?.name == "Cherry Flow for iPad")
        #expect(b.waitingStage(card: "CF-14") == nil)
        #expect(b.waitingStage(card: "CF-99") == nil)
    }

    @Test("the notification names the stage to test") func readyAlert() {
        var b = book()
        _ = b.look(board(["CF-14": .done, "CF-16": .needsYou]), dispatcher: dispatcher(["CF-16": (.asking, "stage")]))
        let a = deliverableAlert(b.deliverables[0])
        #expect(a.title == "Cherry Flow for iPad: production is ready to test")
        #expect(a.card == b.deliverables[0].id)
        var plain = DeliverableBook()
        _ = plain.save(Deliverable(project: "P", feature: "F", name: "Gift cards", promise: "Pay with one"), board: [], dispatcher: DispatcherData())
        #expect(deliverableAlert(plain.deliverables[0]).title == "Gift cards is ready to try")
    }

    // MARK: A stale build

    // CF-355: stale only when main has commits the build lacks (main is not an ancestor of the build) and they change the code.
    private let mainSHA = "e769b0c108468311a212ca83bc0a60e5b8616287"
    private let oldSHA = "da3f45991d144df3ec39510674b9918c4080db52"

    @Test("CF-355 a build equal to main is not stale") func staleBuildEqual() {
        #expect(buildIsStale(built: mainSHA, head: mainSHA, mainInBuild: true, sameTree: true) == false)
        #expect(buildIsStale(built: "e769b0c", head: mainSHA, mainInBuild: nil, sameTree: nil) == false)
    }

    @Test("CF-355 a build behind main is stale") func staleBuildBehind() {
        #expect(buildIsStale(built: oldSHA, head: mainSHA, mainInBuild: false, sameTree: false) == true)
    }

    @Test("CF-355 a build from a branch main already merged, with the same code, is not stale") func staleBuildMergedBranch() {
        #expect(buildIsStale(built: oldSHA, head: mainSHA, mainInBuild: false, sameTree: true) == false)
    }

    @Test("CF-355 a build ahead of main is not stale") func staleBuildAhead() {
        #expect(buildIsStale(built: oldSHA, head: mainSHA, mainInBuild: true, sameTree: false) == false)
    }

    @Test("CF-355 a build off main that lacks main's commits is stale") func staleBuildOffMain() {
        #expect(buildIsStale(built: oldSHA, head: mainSHA, mainInBuild: false, sameTree: false) == true)
    }

    @Test("CF-355 an unknown commit on either side is not stale") func staleBuildUnknown() {
        #expect(buildIsStale(built: nil, head: mainSHA, mainInBuild: false, sameTree: false) == false)
        #expect(buildIsStale(built: oldSHA, head: nil, mainInBuild: false, sameTree: false) == false)
        #expect(buildIsStale(built: oldSHA, head: "", mainInBuild: false, sameTree: false) == false)
        #expect(buildIsStale(built: oldSHA, head: mainSHA, mainInBuild: nil, sameTree: false) == false)
        #expect(buildIsStale(built: oldSHA, head: mainSHA, mainInBuild: false, sameTree: nil) == false)
    }

    @Test("CF-355 reads origin/main, else main, and asks git whether main is in the build") func readsMainForBuild() {
        let repo = URL(fileURLWithPath: "/tmp/cherry-flow")
        let oldSHA = self.oldSHA, mainSHA = self.mainSHA
        let behind = BuildRunner { args in
            if args == ["git", "rev-parse", "--verify", "--quiet", "origin/main^{commit}"] { return CommandResult(status: 0, out: mainSHA + "\n", err: "") }
            if args == ["git", "merge-base", "--is-ancestor", mainSHA, oldSHA] { return CommandResult(status: 1, out: "", err: "") }
            if args == ["git", "diff", "--quiet", oldSHA, mainSHA] { return CommandResult(status: 1, out: "", err: "") }
            return CommandResult(status: 128, out: "", err: "unexpected")
        }
        let r = readMainForBuild(built: oldSHA, repo: repo, runner: behind)
        #expect(r.head == mainSHA && r.mainInBuild == false && r.sameTree == false)

        let localOnly = BuildRunner { args in
            if args.contains("origin/main^{commit}") { return CommandResult(status: 1, out: "", err: "") }
            if args == ["git", "rev-parse", "--verify", "--quiet", "main^{commit}"] { return CommandResult(status: 0, out: mainSHA + "\n", err: "") }
            if args[1] == "merge-base" { return CommandResult(status: 0, out: "", err: "") }
            return CommandResult(status: 128, out: "", err: "unexpected")
        }
        let l = readMainForBuild(built: oldSHA, repo: repo, runner: localOnly)
        #expect(l.head == mainSHA && l.mainInBuild == true)

        let unknownCommit = BuildRunner { args in args[1] == "rev-parse" ? CommandResult(status: 0, out: "e769b0c\n", err: "") : CommandResult(status: 128, out: "", err: "bad object") }
        let u = readMainForBuild(built: oldSHA, repo: repo, runner: unknownCommit)
        #expect(u.mainInBuild == nil)

        let noRepo = BuildRunner { _ in CommandResult(status: 128, out: "", err: "not a git repository") }
        let none = readMainForBuild(built: oldSHA, repo: repo, runner: noRepo)
        #expect(none.head == nil && none.mainInBuild == nil && none.sameTree == nil)
    }

    @Test("CF-355 real git: equal, behind, merged branch, ahead, off main, unknown") func staleBuildRealGit() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cf355-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let git = ProcessRunner()
        func run(_ a: String...) -> String {
            git.run(["git", "-c", "user.name=T", "-c", "user.email=t@example.invalid", "-c", "commit.gpgsign=false"] + a, in: dir).out.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        func commit(_ file: String, _ text: String) -> String {
            try? text.write(to: dir.appendingPathComponent(file), atomically: true, encoding: .utf8)
            _ = run("add", file); _ = run("commit", "-q", "-m", file + text)
            return run("rev-parse", "HEAD")
        }
        func stale(_ built: String) -> Bool {
            let r = readMainForBuild(built: built, repo: dir, runner: git)
            return buildIsStale(built: built, head: r.head, mainInBuild: r.mainInBuild, sameTree: r.sameTree)
        }
        _ = run("init", "-q", "-b", "main")
        let first = commit("a.txt", "1")
        _ = run("checkout", "-q", "-b", "feature")
        let feature = commit("b.txt", "1")
        _ = run("checkout", "-q", "main")
        _ = run("merge", "-q", "--no-ff", "-m", "merge feature", "feature")
        let merged = run("rev-parse", "HEAD")
        #expect(stale(merged) == false)          // equal to main
        #expect(stale(feature) == false)         // a branch main already contains, same code
        #expect(stale(first) == true)            // behind main
        _ = run("checkout", "-q", "-b", "ahead")
        let ahead = commit("c.txt", "1")
        #expect(stale(ahead) == false)           // ahead of main
        _ = run("checkout", "-q", first)
        let off = commit("d.txt", "1")
        #expect(stale(off) == true)              // off main, missing main's commits
        #expect(stale("0123456789abcdef0123456789abcdef01234567") == false) // unknown commit
    }

    @Test("CF-337 closing the banner hides it until main moves") func staleBannerDismissal() {
        #expect(staleBannerShows(stale: true, head: "e769b0c1", dismissedHead: nil) == true)
        #expect(staleBannerShows(stale: true, head: "e769b0c1", dismissedHead: "e769b0c1") == false)
        #expect(staleBannerShows(stale: true, head: "f00dbab2", dismissedHead: "e769b0c1") == true)
        #expect(staleBannerShows(stale: false, head: "e769b0c1", dismissedHead: nil) == false)
    }
}

private struct BuildRunner: CommandRunner {
    let answer: @Sendable ([String]) -> CommandResult
    init(_ answer: @escaping @Sendable ([String]) -> CommandResult) { self.answer = answer }
    func run(_ args: [String], in dir: URL) -> CommandResult { answer(args) }
}
