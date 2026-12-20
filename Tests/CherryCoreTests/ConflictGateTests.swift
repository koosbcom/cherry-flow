import Foundation
import Testing
@testable import CherryCore

// CF-494: agents check and resolve PR merge conflicts before finishing a PR, app-generated instructions carry the rule,
// and the app checks `mergeable` on approvals and automatically returns conflicting PRs to the builder.

private actor ConflictWorld {
    var events: [String] = []
    var state: CardState?
    init(_ state: CardState?) { self.state = state }
    func add(_ s: String) { events.append(s) }
}

private let conflictPR = URL(string: "https://github.com/acme/garden/pull/88")!
private let conflictHead = "ab12cd34ef5678901234567890abcdef12345678"
private let nextHead = "ff99ee88dd7766554433221100ffeeddccbbaa99"

private func conflictAsk(_ head: String = "ab12cd3") -> String {
    "approve to ship. Verifier PASS on \(head); all checks: pass. Level B.\nTo ship: merge \(conflictPR.absoluteString) yourself on GitHub. I close the card when it merges. If the head changes first, I re-verify."
}

private func approvalDecision(_ id: String = "CF-91", ask text: String = conflictAsk(), at: Date = ago(4)) -> Decision {
    var d = classify(ask: text, pr: conflictPR)
    d.card = TaskItem(id: id, shortLink: id, url: URL(string: "cherryflow://card/\(id)")!, project: "Garden",
                      title: "Sync watering times", topic: nil, list: .needsYou, phase: .approval, status: "",
                      running: false, stuck: nil, since: nil, lastActivity: nil, repo: "acme/garden", pr: conflictPR)
    d.ask = TrelloComment(at: at, text: text)
    return d
}

private func approvalState(phase: Phase = .approval, head: String? = conflictHead, builder: String? = "thread-build-42") -> CardState {
    CardState(shortLink: "CF-91", repo: "acme/garden", phase: phase, builder: builder, pr: conflictPR, head: head)
}

@Suite struct ConflictGateTests {
    @Test("CF-494 AC1-AC3 AGENTS.md states the merge-conflict rule, lint/test re-run, and help-request rules")
    func agentsDocStatesConflictRule() throws {
        let agents = try String(contentsOf: packageRoot.appendingPathComponent("AGENTS.md"), encoding: .utf8)
        #expect(agents.contains("## Pull requests and merge conflicts"))
        #expect(agents.contains("git fetch origin <base>"))
        #expect(agents.contains("git merge origin/<base>"))
        #expect(agents.contains("CONFLICTING") && agents.contains("DIRTY"))
        #expect(agents.contains("preserving both sides' intent") || agents.contains("keeping the intent of both sides"))
        #expect(agents.contains("Never discard one side's changes"))
        #expect(agents.contains("force push") || agents.contains("--force"))
        #expect(agents.contains("scripts/lint.sh") && agents.contains("swift test"))
        #expect(agents.contains("product decision"))
        #expect(agents.contains("list every conflicting file"))
        #expect(agents.contains("Never hand a PR to the user in a conflicting state without that explanation"))
    }

    @Test("CF-494 app-generated onboarding AGENTS.md card and SendBack conflict prompt include the rule")
    func generatedInstructionsCarryConflictRule() throws {
        var sheet = ProjectSheet(name: "Lumen", business: "lumen")
        sheet.repos = [SheetRepo(folder: "/tmp/lumen", github: "acme/lumen", createRemote: false, baseBranch: "main", requireCi: true, needsRequiredCheck: false)]
        let cards = onboardingCards(sheet, detected: [], ready: ["acme/lumen"])
        let agentsCard = try #require(cards.first { $0.title.contains("Write AGENTS.md") })
        #expect(agentsCard.desc.contains("merge-conflict rule"))
        #expect(agentsCard.desc.contains("keeping both sides' intent"))
        #expect(agentsCard.desc.contains("lint and tests"))
        #expect(agentsCard.desc.contains("product decision"))
        #expect(agentsCard.desc.contains("conflicting files"))

        let dirty = PRMergeState(mergeable: "CONFLICTING", mergeStateStatus: "DIRTY", headRefOid: conflictHead)
        let manual = try sendBackPlan(state: approvalState(), ask: conflictAsk(), current: dirty, note: "check copy").get()
        #expect(manual.builderMessage.contains("preserving both sides' intent"))
        #expect(manual.builderMessage.contains("run the repo's lint and tests"))
        #expect(manual.builderMessage.contains("product decision"))
        #expect(manual.builderMessage.contains("listing every conflicting file"))
    }

    @Test("CF-494 conflictCheckJobs selects open approvals and skips already-handled or already-auto-sent heads")
    func jobSelectionAndNoLoop() throws {
        let d = approvalDecision()
        let cards = ["CF-91": approvalState()]
        let empty = SendBackLedger()
        let jobs = conflictCheckJobs(decisions: [d], cards: cards, ledger: empty)
        #expect(jobs.count == 1 && jobs[0].card == "CF-91" && jobs[0].head == conflictHead)

        // Already auto-sent for this head: skipped, so a builder that stops without pushing never loops.
        var sentSame = SendBackLedger()
        sentSame.conflictAutoSent["CF-91"] = conflictHead
        #expect(conflictCheckJobs(decisions: [d], cards: cards, ledger: sentSame).isEmpty)

        // A new head on the same card is checked again.
        let newerDecision = approvalDecision(ask: conflictAsk("ff99ee8"), at: ago(1))
        let newerCards = ["CF-91": approvalState(head: nextHead)]
        #expect(conflictCheckJobs(decisions: [newerDecision], cards: newerCards, ledger: sentSame).count == 1)

        // Already in flight, followed, held, or handled: skipped.
        #expect(conflictCheckJobs(decisions: [d], cards: cards, ledger: empty, sending: ["CF-91"]).isEmpty)
        var handled = SendBackLedger()
        handled.handled["CF-91"] = d.ask
        #expect(conflictCheckJobs(decisions: [d], cards: cards, ledger: handled).isEmpty)

        // Backward-compatible decoding of legacy send-backs.json without conflictAutoSent.
        let legacyJSON = #"{"followed":{},"held":{},"owed":{},"handled":{}}"#
        let decoded = try JSONDecoder().decode(SendBackLedger.self, from: Data(legacyJSON.utf8))
        #expect(decoded.conflictAutoSent.isEmpty)
    }

    @Test("CF-494 clean, unknown, closed, and conflicting PR states are handled accurately")
    func evaluateAndAutoSendBackOnConflict() async throws {
        let clean = PRMergeState(mergeable: "MERGEABLE", mergeStateStatus: "CLEAN", headRefOid: conflictHead)
        let unknown = PRMergeState(mergeable: "UNKNOWN", mergeStateStatus: "UNKNOWN", headRefOid: conflictHead)
        let merged = PRMergeState(mergeable: "MERGEABLE", mergeStateStatus: "CLEAN", headRefOid: conflictHead, state: "MERGED")
        let dirty = PRMergeState(mergeable: "CONFLICTING", mergeStateStatus: "DIRTY", headRefOid: conflictHead)

        #expect(evaluatePRConflict(state: approvalState(), ask: conflictAsk(), current: clean) == .mergeable)
        #expect(evaluatePRConflict(state: approvalState(), ask: conflictAsk(), current: unknown) == .unknown)
        #expect(evaluatePRConflict(state: approvalState(), ask: conflictAsk(), current: merged) == .notOpen("MERGED"))
        #expect(evaluatePRConflict(state: approvalState(), ask: conflictAsk(), current: PRMergeState(mergeable: "CONFLICTING", mergeStateStatus: "DIRTY", headRefOid: nextHead)) == .staleHead(nextHead))

        // Clean PR: nothing sent to builder, card stays for the user.
        let cleanWorld = ConflictWorld(approvalState())
        let cleanSteps = SendBackSteps(
            readPR: { .success(clean) },
            readState: { await cleanWorld.state },
            tellBuilder: { _, _ in await cleanWorld.add("builder"); return nil },
            comment: { _ in await cleanWorld.add("comment"); return nil },
            moveToBuilding: { await cleanWorld.add("move"); return nil })
        let cleanResult = try await performConflictSendBack(ask: conflictAsk(), steps: cleanSteps).get()
        let cleanEvents = await cleanWorld.events
        #expect(cleanResult == .checked(.mergeable) && cleanEvents.isEmpty)

        // Conflicting PR: automatically sent back to builder, recorded, commented, and moved to Building.
        let dirtyWorld = ConflictWorld(approvalState())
        var ledger = SendBackLedger()
        let d = approvalDecision()
        let dirtySteps = SendBackSteps(
            readPR: { .success(dirty) },
            readState: { await dirtyWorld.state },
            tellBuilder: { thread, text in await dirtyWorld.add("builder \(thread)\n\(text)"); return nil },
            comment: { text in await dirtyWorld.add("comment\n\(text)"); return nil },
            moveToBuilding: { await dirtyWorld.add("move Building"); return nil },
            record: { _, _ in await dirtyWorld.add("record"); return true })
        let dirtyResult = try await performConflictSendBack(ask: conflictAsk(), steps: dirtySteps).get()
        guard case .sent(let outcome) = dirtyResult else {
            Issue.record("expected .sent outcome for conflicting PR")
            return
        }
        let events = await dirtyWorld.events
        #expect(events.map { $0.components(separatedBy: "\n")[0] } == ["builder thread-build-42", "record", "comment", "move Building"])
        #expect(outcome.progress.complete && outcome.warnings.isEmpty)
        #expect(events[0].contains("merge conflicts with the base branch"))
        #expect(events[0].contains("preserving both sides' intent"))
        #expect(events[0].contains("run the repo's lint and test suite"))
        #expect(events[0].contains("list every conflicting file"))
        #expect(events[2].contains("Sent back to the builder automatically from approval (on ab12cd3)"))
        #expect(events[2].contains("This is not a review send-back."))

        // Once recorded in the ledger, the conflicting approval is hidden from Needs you.
        ledger.conflictAutoSent["CF-91"] = outcome.plan.head
        ledger.followed["CF-91"] = SentBack(plan: outcome.plan, progress: outcome.progress, at: noon)
        ledger.handled["CF-91"] = d.ask
        #expect(withoutSentBack([d], ledger: ledger).isEmpty)
    }

    @Test("CF-494 AC4-AC5 conflicting PR ends either resolved preserving both intents or with a help request listing all conflicting files")
    func realGitConflictResolvedAndHelpRequestVerified() throws {
        let runner = ProcessRunner()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cf-494-conflict-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let bare = root.appendingPathComponent("origin.git")
        let repo = root.appendingPathComponent("work")
        func git(_ args: [String], in dir: URL = repo) -> CommandResult {
            runner.run(["git"] + args, in: dir)
        }

        #expect(git(["init", "--bare", "-b", "main", bare.path], in: root).status == 0)
        #expect(git(["clone", bare.path, repo.path], in: root).status == 0)
        #expect(git(["config", "user.name", "Test Agent"]).status == 0)
        #expect(git(["config", "user.email", "agent@example.com"]).status == 0)

        let file = repo.appendingPathComponent("settings.txt")
        try "timeout=10\n".write(to: file, atomically: true, encoding: .utf8)
        #expect(git(["add", "settings.txt"]).status == 0)
        #expect(git(["commit", "-m", "init"]).status == 0)
        #expect(git(["push", "-u", "origin", "main"]).status == 0)

        // PR branch changes settings.txt (adds retries=3).
        #expect(git(["checkout", "-b", "dsp/cf-test"]).status == 0)
        try "timeout=10\nretries=3\n".write(to: file, atomically: true, encoding: .utf8)
        #expect(git(["commit", "-am", "add retries"]).status == 0)
        #expect(git(["push", "-u", "origin", "dsp/cf-test"]).status == 0)

        // Base branch advances with a conflicting edit to settings.txt (adds maxConnections=20).
        #expect(git(["checkout", "main"]).status == 0)
        try "timeout=10\nmaxConnections=20\n".write(to: file, atomically: true, encoding: .utf8)
        #expect(git(["commit", "-am", "add maxConnections"]).status == 0)
        #expect(git(["push", "origin", "main"]).status == 0)

        // Back on PR branch: fetch base and integrate -> real merge conflict!
        #expect(git(["checkout", "dsp/cf-test"]).status == 0)
        #expect(git(["fetch", "origin", "main"]).status == 0)
        let merge = git(["merge", "origin/main"])
        #expect(merge.status != 0)
        let conflicting = git(["diff", "--name-only", "--diff-filter=U"]).out
            .split(whereSeparator: \.isNewline).map(String.init)
        #expect(conflicting == ["settings.txt"])

        // Outcome B check: if a conflict needs a product decision, help request names every conflicting file and both intents.
        let help = conflictHelpRequest(
            pr: conflictPR,
            baseBranch: "main",
            reason: "Both branches set mutually exclusive default pool modes.",
            conflicts: [ConflictSideSummary(
                file: "settings.txt",
                baseIntent: "Add maxConnections=20 for pool limit",
                branchIntent: "Add retries=3 for transient failures")])
        #expect(missingConflictExplanationFiles(in: help, conflictingFiles: conflicting).isEmpty)
        #expect(missingConflictExplanationFiles(in: "Please resolve conflict.", conflictingFiles: conflicting) == ["settings.txt"])
        #expect(help.contains("Base (main): Add maxConnections=20"))
        #expect(help.contains("PR branch: Add retries=3"))

        // Outcome A check: resolve preserving both intents, commit, push without force, confirm base is an ancestor.
        let resolved = "timeout=10\nmaxConnections=20\nretries=3\n"
        try resolved.write(to: file, atomically: true, encoding: .utf8)
        let content = try String(contentsOf: file, encoding: .utf8)
        #expect(!content.contains("<<<<<<<") && !content.contains("=======") && !content.contains(">>>>>>>"))
        #expect(content.contains("maxConnections=20") && content.contains("retries=3"))
        #expect(git(["add", "settings.txt"]).status == 0)
        #expect(git(["commit", "-m", "merge origin/main preserving both settings"]).status == 0)
        #expect(git(["push", "origin", "dsp/cf-test"]).status == 0)
        #expect(git(["merge-base", "--is-ancestor", "origin/main", "HEAD"]).status == 0)
    }

    @Test("CF-494 localization and machine-read allowlists stay clean for ConflictGate and SendBack")
    func localizationClean() throws {
        for (file, allow) in [
            ("Sources/CherryCore/ConflictGate.swift", "ConflictGate"),
            ("Sources/CherryCore/SendBack.swift", "SendBack"),
            ("Sources/CherryFlow/AppModel+SendBack15.swift", "SendBack"),
            ("Sources/CherryFlow/AppModel+ConflictGate.swift", "SendBack"),
        ] {
            let lines = try sourceLines(file)
            #expect(unlocalizedLiterals(in: lines) == [], "\(file)")
            #expect(untranslatedSentences(in: lines, allow: allow) == [], "\(file)")
        }
        let file = packageRoot.appendingPathComponent("Tests/CherryCoreTests/Fixtures/machine-read/ConflictGate.txt")
        #expect(parseMachineRead(try String(contentsOf: file, encoding: .utf8)).missingReason == [])
    }
}
