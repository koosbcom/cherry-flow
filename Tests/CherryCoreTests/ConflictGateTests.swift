import Foundation
import Testing
@testable import CherryCore

// CF-494: agents must resolve PR merge conflicts before finishing, and the app verifies PR mergeability before
// offering an approval, auto-returning conflicts once per PR+head and escalating unresolved conflicts with every
// conflicting file and both sides' intent. Every repo, PR, thread and commit here is invented.

private actor ConflictWorld {
    var log: [String] = []
    var state: CardState?
    var stateReads = 0
    var stateAfterAskRead: CardState?
    var latestAsk: Result<TrelloComment?, SendBackProblem>
    init(_ state: CardState?, latestAsk: Result<TrelloComment?, SendBackProblem>) {
        self.state = state
        self.latestAsk = latestAsk
    }
    func add(_ s: String) { log.append(s) }
    func nextState() -> CardState? {
        stateReads += 1
        if stateReads >= 2, let switched = stateAfterAskRead { return switched }
        return state
    }
    func readAsk() -> Result<TrelloComment?, SendBackProblem> { latestAsk }
}

private final class ShellRunner: CommandRunner, @unchecked Sendable {
    func run(_ args: [String], in dir: URL) -> CommandResult {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        p.arguments = args
        p.currentDirectoryURL = dir
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        do {
            try p.run()
            p.waitUntilExit()
            return CommandResult(
                status: p.terminationStatus,
                out: String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? "",
                err: String(data: err.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? "")
        } catch {
            return CommandResult(status: 1, out: "", err: "\(error)")
        }
    }
}

private final class StubRunner: CommandRunner, @unchecked Sendable {
    var commands: [[String]] = []
    let handler: ([String]) -> CommandResult
    init(_ handler: @escaping ([String]) -> CommandResult) { self.handler = handler }
    func run(_ args: [String], in dir: URL) -> CommandResult { commands.append(args); return handler(args) }
}

private let conflictPR = URL(string: "https://github.com/acme/garden/pull/91")!
private let otherPR = URL(string: "https://github.com/acme/garden/pull/92")!
private let conflictHead = "aa11bb22cc33dd44ee55ff6677889900aabbccdd"
private let nextHead = "bb22cc33dd44ee55ff6677889900aabbccddeeff"
private let approvalAskText = "approve to ship. Verifier PASS on aa11bb2; all checks: pass. Level B.\nTo ship: merge \(conflictPR.absoluteString) yourself on GitHub. I close the card when it merges."
private let approvalAskComment = TrelloComment(at: Date(timeIntervalSince1970: 1_700_000_000), text: approvalAskText, id: "ask-91")

private func approvalDecision(id: String = "CF-91", pr: URL = conflictPR, ask: TrelloComment = approvalAskComment) -> Decision {
    var d = classify(ask: ask.text, pr: pr)
    d.card = TaskItem(
        id: id, shortLink: id, url: URL(string: "cherryflow://card/\(id)")!, project: "Garden", title: "Merge gate",
        topic: nil, list: .needsYou, phase: .approval, status: "", running: false, stuck: nil, since: nil,
        lastActivity: nil, repo: "acme/garden", pr: pr)
    d.ask = ask
    return d
}

private func questionDecision(id: String = "CF-99") -> Decision {
    var d = classify(ask: "Which pricing tier should be default?", pr: nil)
    d.card = TaskItem(
        id: id, shortLink: id, url: URL(string: "cherryflow://card/\(id)")!, project: "Garden", title: "Pricing question",
        topic: nil, list: .needsYou, phase: .asking, status: "", running: false, stuck: nil, since: nil,
        lastActivity: nil, repo: "acme/garden", pr: nil)
    d.ask = TrelloComment(at: Date(timeIntervalSince1970: 1_700_000_100), text: "Which pricing tier should be default?", id: "ask-99")
    return d
}

private func approvalState(
    phase: Phase = .approval,
    head: String? = conflictHead,
    builder: String? = "thread-build-91",
    pr: URL? = conflictPR
) -> CardState {
    CardState(shortLink: "CF-91", repo: "acme/garden", phase: phase, builder: builder, pr: pr, head: head)
}

private func conflictSteps(_ w: ConflictWorld, pr: Result<PRMergeState, SendBackProblem>) -> SendBackSteps {
    SendBackSteps(
        readPR: { pr },
        readState: { await w.nextState() },
        tellBuilder: { thread, text in await w.add("builder \(thread)\n\(text)"); return nil },
        comment: { text in await w.add("comment\n\(text)"); return nil },
        moveToBuilding: { await w.add("move Building"); return nil },
        record: { plan, progress in await w.add("record \(plan.head) told=\(progress.told)"); return true })
}

/// Creates a real temporary git repo with two conflicting files on a custom base branch.
private func makeConflictingGitRepo(baseBranch: String = "release/2.0") throws -> (dir: URL, baseSHA: String, headSHA: String) {
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent("cf494-conflict-\(UUID().uuidString)")
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    let runner = ShellRunner()
    func git(_ args: String...) -> String {
        let r = runner.run(["git"] + args, in: dir)
        #expect(r.status == 0, "git \(args.joined(separator: " ")) failed: \(r.err) \(r.out)")
        return r.out.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    _ = git("init", "-b", baseBranch)
    _ = git("config", "user.email", "builder@example.com")
    _ = git("config", "user.name", "Builder Test")
    try "timeout = 30\n".write(to: dir.appendingPathComponent("config.txt"), atomically: true, encoding: .utf8)
    try "route = /v1\n".write(to: dir.appendingPathComponent("routes.txt"), atomically: true, encoding: .utf8)
    _ = git("add", "config.txt", "routes.txt")
    _ = git("commit", "-m", "initial config and routes")

    _ = git("checkout", "-b", "feat/rate-limit")
    try "timeout = 30\nrateLimit = 100\n".write(to: dir.appendingPathComponent("config.txt"), atomically: true, encoding: .utf8)
    try "route = /v1/rate-limited\n".write(to: dir.appendingPathComponent("routes.txt"), atomically: true, encoding: .utf8)
    _ = git("commit", "-am", "feat: add rate limit config and endpoint")
    let headSHA = git("rev-parse", "HEAD")

    _ = git("checkout", baseBranch)
    try "timeout = 60\n".write(to: dir.appendingPathComponent("config.txt"), atomically: true, encoding: .utf8)
    try "route = /v2\n".write(to: dir.appendingPathComponent("routes.txt"), atomically: true, encoding: .utf8)
    _ = git("commit", "-am", "fix: raise default timeout and bump route to v2")
    let baseSHA = git("rev-parse", "HEAD")

    return (dir, baseSHA, headSHA)
}

@Suite struct ConflictGateTests {
    @Test("CF-494 F1 AGENTS.md, onboarding prompt, and conflict prompts require local validation, push, and confirmed MERGEABLE on published SHA")
    func rulesRequireLocalValidationPushAndConfirmedMergeable() throws {
        let agents = try String(contentsOf: packageRoot.appendingPathComponent("AGENTS.md"), encoding: .utf8)
        #expect(agents.contains("## Pull requests and merge conflicts"))
        #expect(agents.contains("git fetch origin <base>"))
        #expect(agents.contains("git merge origin/<base>"))
        #expect(agents.contains("Never discard one side's changes"))
        #expect(agents.contains("Never use `--force` or `--force-with-lease` unless strictly necessary"))
        #expect(agents.contains("scripts/lint.sh"))
        #expect(agents.contains("swift test"))
        #expect(agents.contains("mergeable == MERGEABLE"))
        #expect(agents.contains("headRefOid"))
        #expect(agents.contains("neither `DIRTY` nor `UNKNOWN`"))
        #expect(agents.contains("list every conflicting file"))
        #expect(agents.contains("explain what each side"))
        #expect(agents.contains("Never hand a PR to the user in a conflicting state without that explanation"))

        // Order check in AGENTS.md: validate locally before pushing -> publish and confirm MERGEABLE.
        let validateIdx = try #require(agents.range(of: "**Validate locally before pushing.**")?.lowerBound)
        let publishIdx = try #require(agents.range(of: "**Publish and confirm `MERGEABLE` on the published SHA.**")?.lowerBound)
        #expect(validateIdx < publishIdx)

        // Onboarding AGENTS.md card generated by Cherry Flow prescribes the same sequence.
        var sheet = ProjectSheet(name: "Garden", business: "Garden")
        sheet.repos = [SheetRepo(folder: "/w/garden", github: "acme/garden", createRemote: false, baseBranch: "develop", requireCi: true, needsRequiredCheck: false)]
        let cards = onboardingCards(sheet, detected: [], ready: ["acme/garden"])
        let agentsCard = try #require(cards.first { $0.title.contains("AGENTS.md") })
        #expect(agentsCard.desc.contains("resolve conflicts locally keeping both sides' intent"))
        #expect(agentsCard.desc.contains("validate the resolution locally with lint and tests, push to the PR branch, and confirm GitHub reports `MERGEABLE` on the published head SHA (never `UNKNOWN`, `CONFLICTING`, or `DIRTY`)"))
        #expect(agentsCard.desc.contains("listing every conflicting file and what each side intended"))

        // Automatic conflict prompt also enforces local validation -> push -> confirm MERGEABLE on published SHA.
        let dirty = PRMergeState(mergeable: "CONFLICTING", mergeStateStatus: "DIRTY", headRefOid: conflictHead, baseRefName: "develop")
        if case .sendBack(let plan) = evaluatePRConflict(state: approvalState(), expectedPR: conflictPR, ask: approvalAskText, current: dirty) {
            #expect(plan.builderMessage.contains("Validate the resolution locally"))
            #expect(plan.builderMessage.contains("push to the same branch, and confirm on GitHub"))
            #expect(plan.builderMessage.contains("published head SHA reports MERGEABLE (not UNKNOWN, CONFLICTING, or DIRTY)"))
        } else {
            Issue.record("Expected sendBack plan for conflicting PR")
        }
    }

    @Test("CF-494 F2 approval offer is withheld while pending, UNKNOWN, failed, or conflicting, and shown only after matching PR+head+ask is verified MERGEABLE")
    func approvalOfferConditionedOnVerification() async throws {
        let approval = approvalDecision()
        let question = questionDecision()
        let cards = ["CF-91": approvalState()]
        let ledger = SendBackLedger()

        // 1. Pending (unchecked): approval withheld, non-approval question still shown.
        let pending = conflictCheckedDecisions([approval, question], cards: cards, verified: [:], help: [:], board: "cherry")
        #expect(pending.map { $0.card?.id } == ["CF-99"])

        // 2. GitHub returns UNKNOWN: evaluation returns .unknown; approval stays withheld.
        let wUnknown = ConflictWorld(approvalState(), latestAsk: .success(approvalAskComment))
        let unknownPR = PRMergeState(mergeable: "UNKNOWN", mergeStateStatus: "UNKNOWN", headRefOid: conflictHead)
        let rUnknown = try await performConflictSendBack(
            expectedPR: conflictPR, ask: approvalAskComment, steps: conflictSteps(wUnknown, pr: .success(unknownPR)),
            readLatestAsk: { await wUnknown.readAsk() }).get()
        #expect(rUnknown == .checked(.unknown))
        #expect(await wUnknown.log.isEmpty)
        #expect(conflictCheckedDecisions([approval], cards: cards, verified: [:], help: [:], board: "cherry").isEmpty)

        // 3. gh read fails: returns .failure; approval stays withheld.
        let wFail = ConflictWorld(approvalState(), latestAsk: .success(approvalAskComment))
        let rFail = await performConflictSendBack(
            expectedPR: conflictPR, ask: approvalAskComment, steps: conflictSteps(wFail, pr: .failure(SendBackProblem(message: "network timeout"))),
            readLatestAsk: { await wFail.readAsk() })
        if case .failure(let p) = rFail { #expect(p.message.contains("network timeout")) } else { Issue.record("Expected failure") }
        #expect(conflictCheckedDecisions([approval], cards: cards, verified: [:], help: [:], board: "cherry").isEmpty)

        // 4. Conflicting PR: auto-sent back to builder; approval stays hidden.
        let wConflict = ConflictWorld(approvalState(), latestAsk: .success(approvalAskComment))
        let dirtyPR = PRMergeState(mergeable: "CONFLICTING", mergeStateStatus: "DIRTY", headRefOid: conflictHead)
        let rConflict = try await performConflictSendBack(
            expectedPR: conflictPR, ask: approvalAskComment, steps: conflictSteps(wConflict, pr: .success(dirtyPR)),
            readLatestAsk: { await wConflict.readAsk() }).get()
        guard case .sent(let sent) = rConflict else { Issue.record("Expected automatic send-back"); return }
        var afterSend = ledger
        afterSend.followed["CF-91"] = SentBack(plan: sent.plan, progress: sent.progress, at: Date(), board: "cherry")
        afterSend.handled["CF-91"] = approvalAskComment
        #expect(withoutSentBack([approval], ledger: afterSend).isEmpty)

        // 5. Verified MERGEABLE on exact (pr, head, ask): approval is offered.
        let cleanPR = PRMergeState(mergeable: "MERGEABLE", mergeStateStatus: "CLEAN", headRefOid: conflictHead)
        let wClean = ConflictWorld(approvalState(), latestAsk: .success(approvalAskComment))
        let rClean = try await performConflictSendBack(
            expectedPR: conflictPR, ask: approvalAskComment, steps: conflictSteps(wClean, pr: .success(cleanPR)),
            readLatestAsk: { await wClean.readAsk() }).get()
        #expect(rClean == .checked(.mergeable(cleanPR)))
        let verified = ["CF-91": ApprovalVerification(pr: conflictPR, head: conflictHead, ask: approvalAskComment)]
        #expect(conflictCheckedDecisions([approval], cards: cards, verified: verified, help: [:], board: "cherry").map { $0.card?.id } == ["CF-91"])

        // 6. Changing PR URL, head SHA, or approval ask invalidates verification immediately.
        let switchedPR = approvalDecision(pr: otherPR)
        #expect(conflictCheckedDecisions([switchedPR], cards: ["CF-91": approvalState(pr: otherPR)], verified: verified, help: [:], board: "cherry").isEmpty)
        let movedHead = ["CF-91": approvalState(head: nextHead)]
        #expect(conflictCheckedDecisions([approval], cards: movedHead, verified: verified, help: [:], board: "cherry").isEmpty)
        let newerAsk = TrelloComment(at: Date(timeIntervalSince1970: 1_700_000_500), text: approvalAskText, id: "ask-92")
        #expect(conflictCheckedDecisions([approvalDecision(ask: newerAsk)], cards: cards, verified: verified, help: [:], board: "cherry").isEmpty)

        // AppModel.swift wires menuDecisions through conflictCheckedDecisions.
        let model = try sourceLines("Sources/CherryFlow/AppModel.swift").joined(separator: "\n")
        #expect(model.contains("conflictCheckedDecisions(shown, cards: files.value?.cards ?? [:]"))
    }

    @Test("CF-494 F3 builder no-push re-validates conflicts, suspends approval while conflicting, and forwards help request with files and both intents")
    func builderNoPushRevalidatesAndEscalatesConflictHelp() async throws {
        let (dir, baseSHA, headSHA) = try makeConflictingGitRepo(baseBranch: "release/2.0")
        defer { try? FileManager.default.removeItem(at: dir) }
        let runner = ShellRunner()
        let pr = conflictPR
        let ask = TrelloComment(at: Date(timeIntervalSince1970: 1_700_000_000),
                                text: "approve to ship. Verifier PASS on \(headSHA.prefix(7)); all checks: pass. Level B.", id: "ask-np")
        let decision = approvalDecision(pr: pr, ask: ask)
        let cards = ["CF-91": approvalState(head: headSHA, pr: pr)]
        let dirty = PRMergeState(mergeable: "CONFLICTING", mergeStateStatus: "DIRTY", headRefOid: headSHA, baseRefName: "release/2.0")

        // 1. Read failure or UNKNOWN keeps approval suspended (.retry).
        let onFailure = await recheckNoPushConflict(
            pr: pr, head: headSHA, ask: ask, board: "cherry",
            readPR: { .failure(SendBackProblem(message: "gh offline")) },
            inspectConflicts: { _, _ in [] })
        #expect(onFailure == .retry(wait: 60))

        let onUnknown = await recheckNoPushConflict(
            pr: pr, head: headSHA, ask: ask, board: "cherry",
            readPR: { .success(PRMergeState(mergeable: "UNKNOWN", mergeStateStatus: "UNKNOWN", headRefOid: headSHA, baseRefName: "release/2.0")) },
            inspectConflicts: { _, _ in [] })
        #expect(onUnknown == .retry(wait: 15))

        // 2. Still conflicting on no-push: inspects real git repo (read-only) and produces structured ConflictHelpState.
        let onConflict = await recheckNoPushConflict(
            pr: pr, head: headSHA, ask: ask, board: "cherry",
            readPR: { .success(dirty) },
            inspectConflicts: { _, current in
                inspectGitConflicts(repoFolder: dir, baseRef: baseSHA, headRef: headSHA, baseBranch: current.baseBranch, runner: runner)
            })
        guard case .stillConflicting(let help) = onConflict else {
            Issue.record("Expected .stillConflicting, got \(onConflict)"); return
        }
        #expect(help.baseBranch == "release/2.0")
        #expect(Set(help.conflicts.map(\.file)) == ["config.txt", "routes.txt"])
        #expect(missingConflictExplanationFiles(in: help.helpText, conflictingFiles: ["config.txt", "routes.txt"]).isEmpty)
        #expect(help.helpText.contains("Base (release/2.0): fix: raise default timeout and bump route to v2"))
        #expect(help.helpText.contains("PR branch: feat: add rate limit config and endpoint"))

        // Recording conflictHelp keeps the merge approval suspended and forwards a non-merge help decision to the user.
        var ledger = SendBackLedger()
        ledger.conflictAutoSent["CF-91"] = conflictSentMarker(pr: pr, head: headSHA)
        ledger.conflictHelp["CF-91"] = help
        let shown = conflictCheckedDecisions(withoutSentBack([decision], ledger: ledger), cards: cards, verified: [:], help: ledger.conflictHelp, board: "cherry")
        #expect(shown.count == 1)
        let helpDecision = try #require(shown.first)
        #expect(helpDecision.kind == .question)
        #expect(!helpDecision.lowRisk)
        #expect(helpDecision.recommended?.action == .openPR(pr))
        #expect(missingConflictExplanationFiles(in: helpDecision.reason, conflictingFiles: ["config.txt", "routes.txt"]).isEmpty)
        #expect(helpDecision.reason.contains("Base (release/2.0)"))
        #expect(helpDecision.reason.contains("PR branch:"))

        // Already-escalated card is not re-queued for auto-send-back (no infinite loop).
        #expect(conflictCheckJobs(decisions: [decision], cards: cards, ledger: ledger, verified: [:], sending: [], board: "cherry").isEmpty)

        // Ledger round-trips conflictHelp and decodes legacy send-backs.json without conflictHelp / conflictAutoSent.
        let encoded = try JSONEncoder().encode(ledger)
        #expect(try JSONDecoder().decode(SendBackLedger.self, from: encoded) == ledger)
        let legacyJSON = #"{"followed":{},"held":{},"owed":{},"handled":{}}"#
        let legacy = try JSONDecoder().decode(SendBackLedger.self, from: Data(legacyJSON.utf8))
        #expect(legacy.conflictAutoSent.isEmpty && legacy.conflictHelp.isEmpty)

        // 3. When a card was already auto-sent for (pr, head) and still conflicts (e.g. after restart), performConflictSendBack escalates instead of looping.
        let wEsc = ConflictWorld(approvalState(head: headSHA, pr: pr), latestAsk: .success(ask))
        let rEsc = try await performConflictSendBack(
            expectedPR: pr, ask: ask, alreadyAutoSent: true, board: "cherry",
            steps: conflictSteps(wEsc, pr: .success(dirty)),
            readLatestAsk: { await wEsc.readAsk() },
            inspectConflicts: { _, current in
                inspectGitConflicts(repoFolder: dir, baseRef: baseSHA, headRef: headSHA, baseBranch: current.baseBranch, runner: runner)
            }).get()
        guard case .escalated(let escalated) = rEsc else { Issue.record("Expected escalation"); return }
        #expect(escalated.commented && missingConflictExplanationFiles(in: escalated.helpText, conflictingFiles: ["config.txt", "routes.txt"]).isEmpty)
        let escLog = await wEsc.log
        #expect(!escLog.contains { $0.hasPrefix("builder ") })
        #expect(escLog.contains { $0.hasPrefix("comment\nMerge conflict help needed on") })

        // 4. If the PR is now MERGEABLE on no-push, recheck allows restoring the approval.
        let onClean = await recheckNoPushConflict(
            pr: pr, head: headSHA, ask: ask, board: "cherry",
            readPR: { .success(PRMergeState(mergeable: "MERGEABLE", mergeStateStatus: "CLEAN", headRefOid: headSHA, baseRefName: "release/2.0")) },
            inspectConflicts: { _, _ in [] })
        #expect(onClean == .mergeable(head: headSHA, baseBranch: "release/2.0"))

        // 5. If the PR moved to a newer commit or closed, recheck returns .landed.
        let onMoved = await recheckNoPushConflict(
            pr: pr, head: headSHA, ask: ask, board: "cherry",
            readPR: { .success(PRMergeState(mergeable: "MERGEABLE", mergeStateStatus: "CLEAN", headRefOid: nextHead, baseRefName: "release/2.0")) },
            inspectConflicts: { _, _ in [] })
        #expect(onMoved == .landed)
    }

    @Test("CF-494 F4 automatic conflict gate, manual send-back, resume, and mark-delivered share one per-card exclusion lock")
    func sharedPerCardExclusionPreventsOverlap() async throws {
        let lock = CardSendBackLock()
        actor Gate {
            var started: CheckedContinuation<Void, Never>?
            var release: CheckedContinuation<Void, Never>?
            var isStarted = false
            func markStarted() { isStarted = true; started?.resume(); started = nil }
            func waitStarted() async {
                if isStarted { return }
                await withCheckedContinuation { started = $0 }
            }
            func waitRelease() async { await withCheckedContinuation { release = $0 } }
            func resume() { release?.resume(); release = nil }
        }
        let gate = Gate()

        // Start an automatic conflict check on CF-91 that suspends on I/O.
        let autoTask = Task {
            await lock.runIfIdle(card: "CF-91") {
                await gate.markStarted()
                await gate.waitRelease()
                return "auto-conflict-done"
            }
        }
        await gate.waitStarted()
        #expect(await lock.isBusy("CF-91"))

        // While CF-91 is awaiting I/O, manual send-back, finish/resume, and mark-delivered cannot overlap on CF-91.
        let manual = await lock.runIfIdle(card: "CF-91") { "manual-send-back" }
        let resume = await lock.runIfIdle(card: "CF-91") { "finish-send-back" }
        let deliver = await lock.runIfIdle(card: "CF-91") { "mark-delivered" }
        #expect(manual == nil && resume == nil && deliver == nil)

        // A different card (CF-92) is unaffected.
        let other = await lock.runIfIdle(card: "CF-92") { "other-card-ok" }
        #expect(other == "other-card-ok")

        await gate.resume()
        #expect(await autoTask.value == "auto-conflict-done")
        #expect(!(await lock.isBusy("CF-91")))

        // Verify AppModel glue uses the single `sendBack15.sending` set with no separate `checkingConflicts` set.
        let conflictGlue = try sourceLines("Sources/CherryFlow/AppModel+ConflictGate.swift").joined(separator: "\n")
        let sendBackGlue = try sourceLines("Sources/CherryFlow/AppModel+SendBack15.swift").joined(separator: "\n")
        let deliveredGlue = try sourceLines("Sources/CherryFlow/AppModel+Delivered16.swift").joined(separator: "\n")
        #expect(!conflictGlue.contains("checkingConflicts") && !sendBackGlue.contains("checkingConflicts"))
        #expect(conflictGlue.contains("guard !sendBack15.sending.contains(id), !sendBackBlocked(id, delivering: deliveringHere, delivered: deliveryHolds) else { return }"))
        #expect(conflictGlue.contains("sendBack15.sending.insert(id)"))
        #expect(conflictGlue.contains("defer { sendBack15.sending.remove(id) }"))
        #expect(deliveredGlue.contains("if sendBack15.sending.contains(id)"))
    }

    @Test("CF-494 F5 PR identity and approval ask identity are validated before telling the builder")
    func prAndApprovalAskIdentityValidatedBeforeTellingBuilder() async throws {
        let dirty = PRMergeState(mergeable: "CONFLICTING", mergeStateStatus: "DIRTY", headRefOid: conflictHead, baseRefName: "main")

        // 1. Card switched from PR #91 to PR #92 while keeping the exact same head SHA: builder must NOT be triggered.
        let switchedState = approvalState(head: conflictHead, pr: otherPR)
        #expect(evaluatePRConflict(state: switchedState, expectedPR: conflictPR, ask: approvalAskText, current: dirty) == .staleHead(conflictHead))
        let wSwitched = ConflictWorld(switchedState, latestAsk: .success(approvalAskComment))
        let rSwitched = try await performConflictSendBack(
            expectedPR: conflictPR, ask: approvalAskComment, steps: conflictSteps(wSwitched, pr: .success(dirty)),
            readLatestAsk: { await wSwitched.readAsk() }).get()
        #expect(rSwitched == .checked(.staleHead(conflictHead)))
        #expect(await wSwitched.log.isEmpty)

        // conflictCheckJobs also refuses to queue a job whose decision PR disagrees with dispatcher state PR.
        #expect(conflictCheckJobs(decisions: [approvalDecision(pr: conflictPR)], cards: ["CF-91": switchedState], ledger: SendBackLedger()).isEmpty)

        // 2. Same PR and SHA, but a newer approval ask arrived before telling the builder: builder must NOT be triggered.
        let newerAsk = TrelloComment(at: Date(timeIntervalSince1970: 1_700_000_999), text: approvalAskText, id: "ask-92")
        let wNewAsk = ConflictWorld(approvalState(), latestAsk: .success(newerAsk))
        let rNewAsk = try await performConflictSendBack(
            expectedPR: conflictPR, ask: approvalAskComment, steps: conflictSteps(wNewAsk, pr: .success(dirty)),
            readLatestAsk: { await wNewAsk.readAsk() }).get()
        #expect(rNewAsk == .checked(.staleHead(conflictHead)))
        #expect(await wNewAsk.log.isEmpty)

        // 3. Reading comments fails: returns .failure and builder must NOT be triggered.
        let wAskErr = ConflictWorld(approvalState(), latestAsk: .failure(SendBackProblem(message: "comments unavailable")))
        let rAskErr = await performConflictSendBack(
            expectedPR: conflictPR, ask: approvalAskComment, steps: conflictSteps(wAskErr, pr: .success(dirty)),
            readLatestAsk: { await wAskErr.readAsk() })
        #expect(rAskErr == .failure(SendBackProblem(message: "comments unavailable")))
        #expect(await wAskErr.log.isEmpty)

        // 4. Card switches PR between ask verification and telling the builder: second state check catches it before telling builder.
        let wRace = ConflictWorld(approvalState(), latestAsk: .success(approvalAskComment))
        await { await wRace.setStateAfterAskRead(switchedState) }()
        let rRace = try await performConflictSendBack(
            expectedPR: conflictPR, ask: approvalAskComment, steps: conflictSteps(wRace, pr: .success(dirty)),
            readLatestAsk: { await wRace.readAsk() }).get()
        #expect(rRace == .checked(.staleHead(conflictHead)))
        #expect(await wRace.log.isEmpty)
    }

    @Test("CF-494 F6 manual and automatic send-backs use the PR's actual base branch instead of hardcoding main")
    func nonMainBaseBranchUsedInManualAndAutomaticSendBack() throws {
        let json = #"{"mergeable":"CONFLICTING","mergeStateStatus":"DIRTY","headRefOid":"\#(conflictHead)","state":"OPEN","baseRefName":"release/2.0"}"#
        let runner = StubRunner { _ in CommandResult(status: 0, out: json, err: "") }
        let read = try readPRMergeState(conflictPR, runner: runner).get()
        #expect(read.baseRefName == "release/2.0" && read.baseBranch == "release/2.0")
        #expect(runner.commands == [["gh", "pr", "view", conflictPR.absoluteString, "--json", "mergeable,mergeStateStatus,headRefOid,state,baseRefName"]])

        // Manual send-back uses release/2.0, never main.
        let manual = try sendBackPlan(state: approvalState(), ask: approvalAskText, current: read, note: "please fix").get()
        #expect(manual.builderMessage.contains("conflicts with release/2.0"))
        #expect(manual.builderMessage.contains("origin/release/2.0"))
        #expect(!manual.builderMessage.contains("conflicts with main"))

        // Automatic conflict send-back also uses the PR's base branch (develop), never main.
        let developDirty = PRMergeState(mergeable: "CONFLICTING", mergeStateStatus: "DIRTY", headRefOid: conflictHead, baseRefName: "develop")
        if case .sendBack(let autoPlan) = evaluatePRConflict(state: approvalState(), expectedPR: conflictPR, ask: approvalAskText, current: developDirty) {
            #expect(autoPlan.cardComment.contains("conflicts with develop"))
            #expect(autoPlan.builderMessage.contains("git fetch origin develop"))
            #expect(autoPlan.builderMessage.contains("origin/develop"))
            #expect(!autoPlan.builderMessage.contains("main"))
        } else {
            Issue.record("Expected automatic sendBack plan")
        }
    }

    @Test("CF-494 F3 without a local clone, remote conflict inspection isolates only true conflicts and reads real intents from both sides")
    func remoteConflictInspectionIdentifiesOnlyRealConflictsWithRealIntents() async throws {
        let shell = ShellRunner()
        let mergeBase = "0000111122223333444455556666777788889999"
        let baseCommit = "1111222233334444555566667777888899990000"
        let prCommit = conflictHead
        let dirty = PRMergeState(mergeable: "CONFLICTING", mergeStateStatus: "DIRTY", headRefOid: conflictHead, baseRefName: "release/2.0")

        let prCompareJSON = """
        {
          "merge_base_commit": {"sha": "\(mergeBase)"},
          "commits": [{"sha": "\(prCommit)", "commit": {"message": "feat(auth): add refresh token rotation\\n\\ndetails"}}],
          "files": [
            {"filename": "Sources/conflict.swift", "status": "modified"},
            {"filename": "Sources/clean_both.swift", "status": "modified"},
            {"filename": "Sources/pr_only.swift", "status": "added"}
          ]
        }
        """
        let baseCompareJSON = """
        {
          "merge_base_commit": {"sha": "\(mergeBase)"},
          "commits": [{"sha": "\(baseCommit)", "commit": {"message": "fix(auth): raise token expiry to 60m"}}],
          "files": [
            {"filename": "Sources/conflict.swift", "status": "modified"},
            {"filename": "Sources/clean_both.swift", "status": "modified"}
          ]
        }
        """
        let baseFileCommitsJSON = """
        [{"sha": "\(baseCommit)", "commit": {"message": "fix(auth): raise token expiry to 60m"}}]
        """
        let prFileCommitsJSON = """
        [{"sha": "\(prCommit)", "commit": {"message": "feat(auth): add refresh token rotation"}}]
        """

        // Real 3-way files: conflict.swift conflicts on line 2; clean_both.swift edits far-apart lines and merges cleanly.
        let contents: [String: String] = [
            "Sources/conflict.swift@\(mergeBase)": "let header = 1\nlet ttl = 30\nlet footer = 2\n",
            "Sources/conflict.swift@release/2.0": "let header = 1\nlet ttl = 60\nlet footer = 2\n",
            "Sources/conflict.swift@\(conflictHead)": "let header = 1\nlet ttl = 30\nlet rotate = true\nlet footer = 2\n",
            "Sources/clean_both.swift@\(mergeBase)": "line1\nline2\nline3\nline4\nline5\nline6\nline7\nline8\n",
            "Sources/clean_both.swift@release/2.0": "line1-base\nline2\nline3\nline4\nline5\nline6\nline7\nline8\n",
            "Sources/clean_both.swift@\(conflictHead)": "line1\nline2\nline3\nline4\nline5\nline6\nline7\nline8-pr\n",
        ]

        let hybrid = StubRunner { args in
            if args.first == "git" {
                return shell.run(args, in: FileManager.default.temporaryDirectory)
            }
            if args.count >= 3, args[0] == "gh", args[1] == "api" {
                let endpoint = args.last ?? ""
                if endpoint == "repos/acme/garden/compare/release/2.0...\(conflictHead)" {
                    return CommandResult(status: 0, out: prCompareJSON, err: "")
                }
                if endpoint == "repos/acme/garden/compare/\(mergeBase)...release/2.0" {
                    return CommandResult(status: 0, out: baseCompareJSON, err: "")
                }
                if endpoint.hasPrefix("repos/acme/garden/contents/") {
                    let rest = String(endpoint.dropFirst("repos/acme/garden/contents/".count))
                    let parts = rest.split(separator: "?", maxSplits: 1)
                    let file = String(parts[0])
                    let ref = parts.count > 1 ? String(parts[1].dropFirst("ref=".count)).removingPercentEncoding ?? "" : ""
                    if let body = contents["\(file)@\(ref)"] {
                        return CommandResult(status: 0, out: body, err: "")
                    }
                }
                if endpoint.hasPrefix("repos/acme/garden/commits?sha=release%2F2.0") {
                    return CommandResult(status: 0, out: baseFileCommitsJSON, err: "")
                }
                if endpoint.hasPrefix("repos/acme/garden/commits?sha=\(conflictHead)") {
                    return CommandResult(status: 0, out: prFileCommitsJSON, err: "")
                }
            }
            return CommandResult(status: 1, out: "", err: "unhandled: \(args)")
        }

        let summaries = inspectPRConflicts(pr: conflictPR, current: dirty, repoFolder: nil, runner: hybrid)
        #expect(summaries == [
            ConflictSideSummary(
                file: "Sources/conflict.swift",
                baseIntent: "fix(auth): raise token expiry to 60m",
                branchIntent: "feat(auth): add refresh token rotation")
        ])
        let help = conflictHelpRequest(pr: conflictPR, baseBranch: "release/2.0", reason: "Still conflicting", conflicts: summaries)
        #expect(help.contains("Sources/conflict.swift"))
        #expect(help.contains("Base (release/2.0): fix(auth): raise token expiry to 60m"))
        #expect(help.contains("PR branch: feat(auth): add refresh token rotation"))
        #expect(!help.contains("Sources/clean_both.swift"))
        #expect(!help.contains("Sources/pr_only.swift"))

        // If conflict inspection cannot identify any conflicting files, recheck and escalation retry instead of sending an empty help request.
        let retryNoPush = await recheckNoPushConflict(
            pr: conflictPR, head: conflictHead, ask: approvalAskComment, board: "cherry",
            readPR: { .success(dirty) },
            inspectConflicts: { _, _ in [] })
        #expect(retryNoPush == .retry(wait: 60))

        let wEsc = ConflictWorld(approvalState(), latestAsk: .success(approvalAskComment))
        let failEsc = await performConflictSendBack(
            expectedPR: conflictPR, ask: approvalAskComment, alreadyAutoSent: true, board: "cherry",
            steps: conflictSteps(wEsc, pr: .success(dirty)),
            readLatestAsk: { await wEsc.readAsk() },
            inspectConflicts: { _, _ in [] })
        if case .failure = failEsc {
            #expect(await wEsc.log.isEmpty)
        } else {
            Issue.record("Expected failure/retry when no conflicting files could be inspected")
        }
    }

    @Test("CF-494 F7 base branch advance or verification TTL expiry immediately suspends approval and schedules re-check")
    func baseBranchAdvanceAndExpirySuspendApprovalAndScheduleRecheck() throws {
        let approval = approvalDecision()
        let cards = ["CF-91": approvalState()]
        let ledger = SendBackLedger()
        let t0 = Date(timeIntervalSince1970: 1_700_001_000)
        let verified = [
            "CF-91": ApprovalVerification(
                pr: conflictPR, head: conflictHead, ask: approvalAskComment,
                baseBranch: "main", baseHead: "base1111", verifiedAt: t0, board: "cherry")
        ]
        let baseKey = baseHeadKey(repo: "acme/garden", branch: "main")

        // 1. Fresh verification with matching base head: approval is offered and 0 re-checks are scheduled.
        let freshBase = [baseKey: "base1111"]
        let freshNow = t0.addingTimeInterval(10)
        #expect(conflictCheckedDecisions([approval], cards: cards, verified: verified, help: [:], baseHeads: freshBase, now: freshNow, board: "cherry").map { $0.card?.id } == ["CF-91"])
        #expect(conflictCheckJobs(decisions: [approval], cards: cards, ledger: ledger, verified: verified, baseHeads: freshBase, now: freshNow, board: "cherry").isEmpty)

        // 2. Base branch advances to base2222 while PR head SHA is unchanged: approval is immediately suspended and re-check is scheduled.
        let advancedBase = [baseKey: "base2222"]
        #expect(conflictCheckedDecisions([approval], cards: cards, verified: verified, help: [:], baseHeads: advancedBase, now: freshNow, board: "cherry").isEmpty)
        let jobsOnAdvance = conflictCheckJobs(decisions: [approval], cards: cards, ledger: ledger, verified: verified, baseHeads: advancedBase, now: freshNow, board: "cherry")
        #expect(jobsOnAdvance.map(\.card) == ["CF-91"])

        // 3. Verification TTL expires even without an observed baseHead change: approval is suspended and re-check is scheduled.
        let expiredNow = t0.addingTimeInterval(conflictVerificationTTL)
        #expect(conflictCheckedDecisions([approval], cards: cards, verified: verified, help: [:], baseHeads: freshBase, now: expiredNow, board: "cherry").isEmpty)
        let jobsOnExpiry = conflictCheckJobs(decisions: [approval], cards: cards, ledger: ledger, verified: verified, baseHeads: freshBase, now: expiredNow, board: "cherry")
        #expect(jobsOnExpiry.map(\.card) == ["CF-91"])

        // 4. readBaseBranchHead queries GitHub commits API with encoded branch name.
        let runner = StubRunner { _ in CommandResult(status: 0, out: "base2222\n", err: "") }
        #expect(readBaseBranchHead(pr: conflictPR, baseBranch: "release/2.0", runner: runner) == "base2222")
        #expect(runner.commands == [["gh", "api", "repos/acme/garden/commits/release%2F2.0", "--jq", ".sha"]])

        // 5. AppModel wires baseHeads and now into menuDecisions and polls remote base tips.
        let model = try sourceLines("Sources/CherryFlow/AppModel.swift").joined(separator: "\n")
        let gate = try sourceLines("Sources/CherryFlow/AppModel+ConflictGate.swift").joined(separator: "\n")
        #expect(model.contains("baseHeads: sendBack15.baseHeads, now: now"))
        #expect(gate.contains("refreshVerifiedBaseHeads(data, now, board: board)"))
    }

    @Test("CF-494 F8 iPad remote decision includes full conflict explanation with files and both intents on escalation")
    func remoteDecisionQuestionIncludesConflictExplanationWhenEscalated() throws {
        let approval = approvalDecision()
        #expect(remoteDecisionQuestion(approval, escalated: false) == approval.question)

        let summaries = [
            ConflictSideSummary(file: "config.txt", baseIntent: "raise timeout to 60", branchIntent: "add rateLimit = 100"),
            ConflictSideSummary(file: "routes.txt", baseIntent: "bump route to /v2", branchIntent: "add /rate-limited suffix"),
        ]
        let helpText = conflictHelpRequest(pr: conflictPR, baseBranch: "release/2.0", reason: "Still conflicting after builder stopped", conflicts: summaries)
        let help = ConflictHelpState(pr: conflictPR, baseBranch: "release/2.0", head: conflictHead, ask: approvalAskComment,
                                     reason: "Still conflicting", conflicts: summaries, helpText: helpText, commented: true, board: "cherry")
        let escalated = conflictHelpDecision(from: approval, help: help)
        let remoteText = remoteDecisionQuestion(escalated, escalated: true)
        #expect(remoteText.contains(escalated.question))
        #expect(remoteText.contains("config.txt") && remoteText.contains("routes.txt"))
        #expect(remoteText.contains("Base (release/2.0): raise timeout to 60"))
        #expect(remoteText.contains("PR branch: add rateLimit = 100"))

        let routes = try sourceLines("Sources/CherryStore/RemoteRoutes.swift").joined(separator: "\n")
        #expect(routes.contains("conflictCheckedDecisions("))
        #expect(routes.contains("remoteDecisionQuestion(d, escalated: escalated)"))
    }

    @Test("CF-494 F9 real git conflict with bare remote: normal push, base ancestry, zero published conflict markers, and preserved intents")
    func realGitConflictResolvedOrEscalated() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("cf494-remote-\(UUID().uuidString)")
        let bare = root.appendingPathComponent("origin.git")
        let (dir, baseSHA, headSHA) = try makeConflictingGitRepo(baseBranch: "main")
        defer {
            try? fm.removeItem(at: root)
            try? fm.removeItem(at: dir)
        }
        try fm.createDirectory(at: bare, withIntermediateDirectories: true)
        let runner = ShellRunner()
        func git(_ args: [String], in repo: URL = dir) -> String {
            let r = runner.run(["git"] + args, in: repo)
            #expect(r.status == 0, "git \(args.joined(separator: " ")) failed: \(r.err) \(r.out)")
            return r.out.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        // Publish initial main and feat/rate-limit to temporary bare remote.
        _ = git(["init", "--bare"], in: bare)
        _ = git(["remote", "add", "origin", bare.path])
        _ = git(["push", "-u", "origin", "main"])
        _ = git(["push", "-u", "origin", "feat/rate-limit"])

        // Escalation path: inspectGitConflicts lists every conflicting file and each side's intent without touching working tree.
        let summaries = inspectGitConflicts(repoFolder: dir, baseRef: baseSHA, headRef: headSHA, baseBranch: "main", runner: runner)
        let help = conflictHelpRequest(
            pr: conflictPR, baseBranch: "main",
            reason: "Product decision needed on default timeout and route version",
            conflicts: summaries)
        #expect(missingConflictExplanationFiles(in: help, conflictingFiles: ["config.txt", "routes.txt"]).isEmpty)
        #expect(help.contains("Base (main):") && help.contains("PR branch:"))

        // Resolution path: fetch origin/main, merge into PR branch, resolve preserving both sides' intent, check staged diff BEFORE commit, then push normally (no --force).
        _ = git(["checkout", "feat/rate-limit"])
        _ = git(["fetch", "origin", "main"])
        let merge = runner.run(["git", "merge", "origin/main"], in: dir)
        #expect(merge.status != 0)
        try "timeout = 60\nrateLimit = 100\n".write(to: dir.appendingPathComponent("config.txt"), atomically: true, encoding: .utf8)
        try "route = /v2/rate-limited\n".write(to: dir.appendingPathComponent("routes.txt"), atomically: true, encoding: .utf8)
        _ = git(["add", "config.txt", "routes.txt"])
        // Check staged changes BEFORE committing so conflict markers would actually be caught.
        #expect(runner.run(["git", "diff", "--cached", "--check"], in: dir).status == 0)
        _ = git(["commit", "--no-edit"])

        // Normal push (no --force / --force-with-lease) succeeds cleanly.
        let push = runner.run(["git", "push", "origin", "feat/rate-limit"], in: dir)
        #expect(push.status == 0, "Normal push failed: \(push.err) \(push.out)")
        _ = git(["fetch", "origin"])

        // Published PR branch has origin/main as an ancestor and merges cleanly with origin/main.
        #expect(runner.run(["git", "merge-base", "--is-ancestor", "origin/main", "origin/feat/rate-limit"], in: dir).status == 0)
        #expect(runner.run(["git", "merge-tree", "--write-tree", "--name-only", "origin/main", "origin/feat/rate-limit"], in: dir).status == 0)

        // Inspect PUBLISHED committed blobs directly on the bare remote for zero conflict markers and preserved intents from both sides.
        let publishedConfig = git(["--git-dir", bare.path, "show", "refs/heads/feat/rate-limit:config.txt"], in: root)
        let publishedRoutes = git(["--git-dir", bare.path, "show", "refs/heads/feat/rate-limit:routes.txt"], in: root)
        for text in [publishedConfig, publishedRoutes] {
            #expect(!text.contains("<<<<<<<") && !text.contains("=======") && !text.contains(">>>>>>>"))
        }
        #expect(publishedConfig.contains("timeout = 60") && publishedConfig.contains("rateLimit = 100"))
        #expect(publishedRoutes.contains("/v2/rate-limited"))
    }

    @Test("CF-494 localization and machine-read allowlists stay clean for ConflictGate and SendBack")
    func localizationClean() throws {
        let data = try Data(contentsOf: packageRoot.appendingPathComponent("Sources/CherryFlow/Resources/SendBack.xcstrings"))
        #expect(catalogProblems(data).isEmpty)
        let strings = try #require((try JSONSerialization.jsonObject(with: data) as? [String: Any])?["strings"] as? [String: Any])
        let coreLines = try sourceLines("Sources/CherryCore/ConflictGate.swift")
        let keys = sourceLiterals(coreLines).filter { $0.call == "coreText" && $0.argument == 0 && $0.label == nil }.map(\.text)
        for key in keys where key != "Look at the pull request" && key != "Opens it on GitHub." {
            #expect(strings[key] != nil, "\(key) is not in SendBack.xcstrings")
        }
        #expect(untranslatedSentences(in: coreLines, allow: "ConflictGate") == [])
        let glueLines = try sourceLines("Sources/CherryFlow/AppModel+ConflictGate.swift")
        #expect(unlocalizedLiterals(in: glueLines) == [])
        #expect(untranslatedSentences(in: glueLines, allow: "SendBack") == [])
        let allowFile = packageRoot.appendingPathComponent("Tests/CherryCoreTests/Fixtures/machine-read/ConflictGate.txt")
        #expect(parseMachineRead(try String(contentsOf: allowFile, encoding: .utf8)).missingReason == [])
    }
}

private extension ConflictWorld {
    func setStateAfterAskRead(_ s: CardState?) { stateAfterAskRead = s }
}
