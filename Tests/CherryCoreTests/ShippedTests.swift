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

    // CF-355: stale only when main has commits the build lacks, unless main's tip is the merge that brought the build in.
    private let mainSHA = "e769b0c108468311a212ca83bc0a60e5b8616287"
    private let oldSHA = "da3f45991d144df3ec39510674b9918c4080db52"

    @Test("CF-355 a build equal to main is not stale") func staleBuildEqual() {
        #expect(buildIsStale(built: mainSHA, head: mainSHA, mainInBuild: true, mergedByHead: nil) == false)
        #expect(buildIsStale(built: "e769b0c", head: mainSHA, mainInBuild: nil, mergedByHead: nil) == false)
    }

    @Test("CF-355 a build behind main is stale") func staleBuildBehind() {
        #expect(buildIsStale(built: oldSHA, head: mainSHA, mainInBuild: false, mergedByHead: false) == true)
    }

    @Test("CF-355 a build from a branch whose merge is main's tip is not stale") func staleBuildMergedBranch() {
        #expect(buildIsStale(built: oldSHA, head: mainSHA, mainInBuild: false, mergedByHead: true) == false)
    }

    @Test("CF-355 a build ahead of main is not stale") func staleBuildAhead() {
        #expect(buildIsStale(built: oldSHA, head: mainSHA, mainInBuild: true, mergedByHead: nil) == false)
    }

    @Test("CF-355 an unknown commit on either side is not stale") func staleBuildUnknown() {
        #expect(buildIsStale(built: nil, head: mainSHA, mainInBuild: false, mergedByHead: false) == false)
        #expect(buildIsStale(built: oldSHA, head: nil, mainInBuild: false, mergedByHead: false) == false)
        #expect(buildIsStale(built: oldSHA, head: "", mainInBuild: false, mergedByHead: false) == false)
        #expect(buildIsStale(built: oldSHA, head: mainSHA, mainInBuild: nil, mergedByHead: false) == false)
        #expect(buildIsStale(built: oldSHA, head: mainSHA, mainInBuild: false, mergedByHead: nil) == false)
    }

    @Test("CF-355 reads main by full ref names and asks git how the build relates to it") func readsMainForBuild() {
        let repo = URL(fileURLWithPath: "/tmp/cherry-flow")
        let oldSHA = self.oldSHA, mainSHA = self.mainSHA
        let behind = BuildRunner { args in
            if args == ["git", "show-ref", "--verify", "--hash", "refs/remotes/origin/main"] { return CommandResult(status: 0, out: mainSHA + "\n", err: "") }
            if args == ["git", "show-ref", "--verify", "--hash", "refs/heads/main"] { return CommandResult(status: 1, out: "", err: "") }
            if args == ["git", "merge-base", "--is-ancestor", mainSHA, oldSHA] { return CommandResult(status: 1, out: "", err: "") }
            if args == ["git", "merge-base", "--is-ancestor", oldSHA, mainSHA] { return CommandResult(status: 0, out: "", err: "") }
            if args == ["git", "merge-base", "--is-ancestor", oldSHA, mainSHA + "^1"] { return CommandResult(status: 0, out: "", err: "") }
            return CommandResult(status: 128, out: "", err: "unexpected")
        }
        let r = readMainForBuild(built: oldSHA, repo: repo, runner: behind)
        #expect(r.head == mainSHA && r.mainInBuild == false && r.mergedByHead == false)

        let unknownCommit = BuildRunner { args in args[1] == "show-ref" ? CommandResult(status: 0, out: "e769b0c\n", err: "") : CommandResult(status: 128, out: "", err: "bad object") }
        let u = readMainForBuild(built: oldSHA, repo: repo, runner: unknownCommit)
        #expect(u.mainInBuild == nil && u.mergedByHead == nil)

        let noRepo = BuildRunner { _ in CommandResult(status: 128, out: "", err: "not a git repository") }
        let none = readMainForBuild(built: oldSHA, repo: repo, runner: noRepo)
        #expect(none.head == nil && none.mainInBuild == nil && none.mergedByHead == nil)
    }

    /// A temporary repo with a committer, for the real-git cases.
    private struct TempRepo {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cf355-\(UUID().uuidString)")
        let git = ProcessRunner()
        init() throws {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            _ = run("init", "-q", "-b", "main")
        }
        @discardableResult func run(_ a: String...) -> String {
            git.run(["git", "-c", "user.name=T", "-c", "user.email=t@example.invalid", "-c", "commit.gpgsign=false"] + a, in: dir).out.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        func commit(_ file: String, _ text: String) -> String {
            try? text.write(to: dir.appendingPathComponent(file), atomically: true, encoding: .utf8)
            run("add", file); run("commit", "-q", "-m", file + text)
            return run("rev-parse", "HEAD")
        }
        func stale(_ built: String, in folder: URL? = nil) -> Bool {
            let r = readMainForBuild(built: built, repo: folder ?? dir, runner: git)
            return buildIsStale(built: built, head: r.head, mainInBuild: r.mainInBuild, mergedByHead: r.mergedByHead)
        }
        func remove() { try? FileManager.default.removeItem(at: dir) }
    }

    @Test("CF-355 real git: equal, behind, merged branch with another tree, ahead, off main, unknown") func staleBuildRealGit() throws {
        let g = try TempRepo(); defer { g.remove() }
        let first = g.commit("a.txt", "1")
        g.run("checkout", "-q", "-b", "feature")
        let feature = g.commit("b.txt", "1")
        g.run("checkout", "-q", "main")
        let other = g.commit("e.txt", "1")                 // main moves on before the merge, so the trees differ
        g.run("merge", "-q", "--no-ff", "-m", "merge feature", "feature")
        let merged = g.run("rev-parse", "HEAD")
        #expect(!g.run("diff", "--name-only", feature, merged).isEmpty)
        #expect(g.stale(merged) == false)                  // equal to main
        #expect(g.stale(feature) == false)                 // a branch main's tip just merged, other tree
        #expect(g.stale(other) == true)                    // an old commit of main itself
        #expect(g.stale(first) == true)                    // behind main
        #expect(g.stale(feature, in: g.dir.appendingPathComponent(".git")) == false) // read inside the git folder, as build-app.sh records it
        #expect(g.stale(first, in: g.dir.appendingPathComponent(".git")) == true)
        g.run("checkout", "-q", "-b", "ahead")
        let ahead = g.commit("c.txt", "1")
        #expect(g.stale(ahead) == false)                   // ahead of main
        g.run("checkout", "-q", first)
        let off = g.commit("d.txt", "1")
        #expect(g.stale(off) == true)                      // off main, missing main's commits
        #expect(g.stale("0123456789abcdef0123456789abcdef01234567") == false) // unknown commit
        g.run("checkout", "-q", "main")
        _ = g.commit("f.txt", "1")
        #expect(g.stale(feature) == true)                  // main moved past the merge: it has commits the build lacks
    }

    @Test("CF-355 real git: sibling commits with the same code are stale") func staleBuildSiblingSameTree() throws {
        let g = try TempRepo(); defer { g.remove() }
        _ = g.commit("a.txt", "1")
        g.run("checkout", "-q", "-b", "side")
        let side = g.commit("b.txt", "1")
        g.run("checkout", "-q", "main")
        try "1".write(to: g.dir.appendingPathComponent("b.txt"), atomically: true, encoding: .utf8)
        g.run("add", "b.txt"); g.run("commit", "-q", "-m", "the same change, another commit")
        let mainTip = g.run("rev-parse", "HEAD")
        #expect(mainTip != side && g.run("diff", "--name-only", side, mainTip).isEmpty)
        #expect(g.stale(side) == true)
    }

    @Test("CF-355 real git: main is the newer of origin/main and main, by full ref names") func staleBuildRefs() throws {
        let g = try TempRepo(); defer { g.remove() }
        let old = g.commit("a.txt", "1")
        let tip = g.commit("a.txt", "2")
        // A pull by URL moved local main past the remote ref: the newer local main counts.
        g.run("update-ref", "refs/remotes/origin/main", old)
        #expect(g.stale(old) == true)
        // A clone kept on another branch: local main is behind the fetched remote ref, which counts.
        g.run("update-ref", "refs/remotes/origin/main", tip)
        g.run("update-ref", "refs/heads/main", old)
        g.run("checkout", "-q", "--detach", tip)
        #expect(g.stale(old) == true)
        // A tag called origin/main pointing at the build is never read.
        g.run("tag", "origin/main", old)
        #expect(g.stale(old) == true)
        // No remote ref, and a tag named like it pointing past the build: only local main counts, which equals the build.
        g.run("update-ref", "-d", "refs/remotes/origin/main")
        g.run("tag", "refs/remotes/origin/main", tip)
        g.run("update-ref", "refs/heads/main", old)
        #expect(g.stale(old) == false)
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
