import Foundation
import Testing
@testable import CherryCore

// CF-279: single-PR production rollout card (Approve PR / Request changes), merged + deploy commit display,
// and fix card on the feature branch.

@Suite struct SinglePRRolloutTests {
    private let greenNote = """
    Builder | Single PR: owner/repo#12@abc1234
    PR link: https://github.com/owner/repo/pull/12
    Checks: owner/repo: green
    Rules: owner/repo: dismiss stale on, last push approval off
    Task: CF-101 Add footer | commits: 1111111 | review: 1 round, PASS
    Task: CF-102 Style footer | commits: 2222222 | review: 1 round, PASS
    """

    @Test("S3 aprovar só com checks verdes e sem conflito") func approveOnlyWhenGreenAndClean() throws {
        let ok = try #require(rolloutChoice(note: greenNote))
        #expect(ok.prs == [SinglePRRef(repo: "owner/repo", number: 12, sha: "abc1234")])
        #expect(ok.link(for: ok.prs[0]) == URL(string: "https://github.com/owner/repo/pull/12"))
        #expect(ok.canApprove)
        #expect(ok.approveAnswer == "approve owner/repo@abc1234")
        #expect(ok.taskSummaries == [
            "CF-101 Add footer | commits: 1111111 | review: 1 round, PASS",
            "CF-102 Style footer | commits: 2222222 | review: 1 round, PASS",
        ])
        #expect(ok.checks == [SinglePRRolloutLine(label: "Checks", value: "owner/repo: green", isProblem: false)])
        #expect(ok.rules == [SinglePRRolloutLine(label: "Rules", value: "owner/repo: dismiss stale on, last push approval off", isProblem: false)])
        #expect(ok.conflicts.isEmpty)
        #expect(ok.reviews.isEmpty)

        // Red checks disable Approve PR and clear the answer.
        let redNote = """
        Single PR: owner/repo#12@abc1234
        Checks: owner/repo: red
        Task: CF-101 Add footer | commits: 1111111 | review: PASS
        """
        let red = try #require(rolloutChoice(note: redNote))
        #expect(!red.canApprove)
        #expect(red.approveAnswer == nil)
        #expect(red.checks == [SinglePRRolloutLine(label: "Checks", value: "owner/repo: red", isProblem: true)])

        // Conflict disables Approve PR, clears the answer, and shows the conflicting files.
        let conflictNote = """
        Single PR: owner/repo#12@abc1234
        Checks: owner/repo: green
        Conflict: owner/repo: Sources/Footer.swift, README.md
        """
        let conflicted = try #require(rolloutChoice(note: conflictNote))
        #expect(!conflicted.canApprove)
        #expect(conflicted.approveAnswer == nil)
        #expect(conflicted.conflicts == [SinglePRRolloutLine(label: "Conflict", value: "owner/repo: Sources/Footer.swift, README.md", isProblem: true)])

        // Standalone conflict note (stopped before listing Single PR) still shows the conflict with Approve disabled.
        let conflictOnly = try #require(rolloutChoice(note: "Builder | Conflict: owner/repo: README.md"))
        #expect(!conflictOnly.canApprove)
        #expect(conflictOnly.approveAnswer == nil)
        #expect(conflictOnly.conflicts == [SinglePRRolloutLine(label: "Conflict", value: "owner/repo: README.md", isProblem: true)])

        // Non-single-PR notes return nil.
        #expect(rolloutChoice(note: "Link: https://example.com\nPinned: owner/repo@abc1234") == nil)
        #expect(rolloutChoice(note: "Single PR: on") == nil)
    }

    @Test("S3 review do GitHub é informativo e CHANGES_REQUESTED bloqueia aprovação") func githubReviewLine() throws {
        // GitHub APPROVED is shown as an info line only; Approve PR still produces the approve answer on the button.
        let approved = try #require(rolloutChoice(note: greenNote + "\nReview: owner/repo#12 APPROVED"))
        #expect(approved.canApprove)
        #expect(approved.approveAnswer == "approve owner/repo@abc1234")
        #expect(approved.reviews == [SinglePRRolloutLine(label: "Review", value: "owner/repo#12 APPROVED", isProblem: false)])

        // GitHub CHANGES_REQUESTED disables Approve PR and clears the answer (including markdown formatting).
        let blocked = try #require(rolloutChoice(note: greenNote + "\nReview: owner/repo#12 CHANGES_REQUESTED"))
        #expect(!blocked.canApprove)
        #expect(blocked.approveAnswer == nil)
        #expect(blocked.reviews == [SinglePRRolloutLine(label: "Review", value: "owner/repo#12 CHANGES_REQUESTED", isProblem: true)])

        let boldBlocked = try #require(rolloutChoice(note: greenNote + "\n**Review:** **owner/repo#12**: **CHANGES_REQUESTED**"))
        #expect(!boldBlocked.canApprove && boldBlocked.approveAnswer == nil)
        #expect(boldBlocked.reviews == [SinglePRRolloutLine(label: "Review", value: "owner/repo#12 CHANGES_REQUESTED", isProblem: true)])

        // Multi-repo: CHANGES_REQUESTED on any PR blocks approval even when another PR is APPROVED.
        let multi = """
        Single PR: owner/one#1@aaaaaaa
        Single PR: owner/two#2@bbbbbbb
        Checks: owner/one: green
        Checks: owner/two: green
        Review: owner/one#1 APPROVED
        Review: owner/two#2 CHANGES_REQUESTED
        """
        let multiBlocked = try #require(rolloutChoice(note: multi))
        #expect(!multiBlocked.canApprove)
        #expect(multiBlocked.approveAnswer == nil)
        #expect(multiBlocked.reviews.count == 2)
    }

    @Test("S3 merge e deploy mostrados na entrega") func mergedAndDeployShown() throws {
        let mergedNote = """
        Builder | Merged: owner/repo#12@def5678
        Rollback: owner/repo@old1111
        Link: https://app.example.com
        Pinned: owner/repo@def5678
        """
        let shown = try #require(rolloutMerged(note: mergedNote))
        #expect(shown.merged == [SinglePRRef(repo: "owner/repo", number: 12, sha: "def5678")])
        #expect(shown.pinned == ["owner/repo@def5678"])
        #expect(shown.mergedLines == [SinglePRRolloutLine(label: "Merged", value: "owner/repo#12@def5678")])
        #expect(shown.pinnedLines == [SinglePRRolloutLine(label: "Deploy commit", value: "owner/repo@def5678")])
        #expect(shown.link(for: shown.merged[0]) == URL(string: "https://github.com/owner/repo/pull/12"))

        // Combined across separate comments and a kept stage note.
        let comments = [
            greenNote,
            "Dispatcher | Needs you: Builder is blocked (decision): approve single PR",
            "approve owner/repo@abc1234",
            "Builder | Merged: owner/repo#12@def5678",
            "Builder | Link: https://app.example.com\nPinned: owner/repo@def5678",
        ]
        #expect(pendingRolloutChoice(comments: comments) == nil)
        let fromComments = try #require(rolloutMerged(comments: comments, stageNote: nil))
        #expect(fromComments.merged == [SinglePRRef(repo: "owner/repo", number: 12, sha: "def5678")])
        #expect(fromComments.pinned == ["owner/repo@def5678"])

        // Preserving Merged: lines on the kept stage note survives restarts.
        let preserved = withMergedLines(note: "Builder | Link: https://app.example.com\nPinned: owner/repo@def5678", comments: comments)
        #expect(isStageNote(preserved))
        let reloaded = try #require(rolloutMerged(note: preserved))
        #expect(reloaded.merged == [SinglePRRef(repo: "owner/repo", number: 12, sha: "def5678")])
        #expect(reloaded.pinned == ["owner/repo@def5678"])

        // Regular stage note without Merged: returns nil.
        #expect(rolloutMerged(note: "Link: https://app.example.com\nPinned: owner/repo@def5678") == nil)

        // Pending rollout choice detects an open ask and knows once approval was sent.
        let asking = [greenNote, "Dispatcher | Needs you: Builder is blocked (decision): approve single PR"]
        #expect(pendingRolloutChoice(comments: asking)?.approveAnswer == "approve owner/repo@abc1234")
        #expect(!rolloutApprovalSent(comments: asking, answer: "approve owner/repo@abc1234"))
        #expect(rolloutApprovalSent(comments: asking + ["approve owner/repo@abc1234"], answer: "approve owner/repo@abc1234"))
    }

    @Test("S4 pedir mudanças vira correção na branch da feature") func requestChangesCreatesFixOnFeatureBranch() throws {
        // Request changes requires non-empty text and builds the one-line changes answer.
        #expect(singlePRChangesAnswer("   \n\t  ") == nil)
        #expect(singlePRChangesAnswer("Ajustar rodapé\nno mobile") == "changes: Ajustar rodapé no mobile")

        // Single-PR deliverable with only prod stage (no local stage), waiting in Needs you with resume.to == "building".
        var d = Deliverable(id: "d1", project: "Shop", feature: "Rodapé novo", name: "Rodapé")
        d.singlePR = true
        d.stages = [Stage(kind: .prod, environment: "production", defaultEnvironment: true, card: "CF-50")]
        let board = [
            FeatureCard(id: "CF-40", project: "Shop", feature: "Rodapé novo", seen: SeenCard(title: "Task 1", shortLink: "t1", stage: .done, started: true)),
            FeatureCard(id: "CF-50", project: "Shop", feature: "Rodapé novo", seen: SeenCard(title: "Prod stage", shortLink: "p1", stage: .needsYou, started: true)),
        ]
        let dispatcher = DispatcherData(cards: [
            "CF-40": CardState(shortLink: "t1", repo: "owner/repo", phase: .done),
            "CF-50": CardState(shortLink: "p1", repo: "owner/repo", phase: .asking, resumeTo: "building"),
        ])
        var book = DeliverableBook()
        let saved = book.save(d, board: board, dispatcher: dispatcher)
        #expect(saved)
        #expect(book.deliverables[0].awaiting == nil) // blocked decision, not STAGE READY yet
        let rejectedOK = book.rejectStage("d1", text: "Ajustar rodapé no mobile", stage: .prod, now: noon)
        #expect(rejectedOK)
        let rejected = book.deliverables[0]
        #expect(rejected.stages[0].decided == .rejected)
        #expect(rejected.complaint?.text == "Ajustar rodapé no mobile")

        // Fix card gets Base: feature/<slug> from stageFixBranch(d), even without a local stage.
        let fixDesc = "Topic: Rodapé novo\nRepo: owner/repo\n\n## Goal\nFix footer"
        let branch = try #require(stageFixBranch(rejected))
        #expect(branch == featureBranch("Rodapé novo"))
        let singleFixDesc = settingBase(fixDesc, to: branch)
        #expect(singleFixDesc.contains("Base: \(branch)"))

        // Deliverable with singlePR off and no local stage keeps no Base: on the fix card.
        var off = Deliverable(id: "d2", project: "Shop", feature: "Rodapé novo", name: "Rodapé")
        off.singlePR = false
        off.stages = [Stage(kind: .prod, environment: "production", defaultEnvironment: true, card: "CF-51")]
        #expect(stageFixBranch(off) == nil)
        let offFixDesc = settingBase(fixDesc, to: stageFixBranch(off))
        #expect(!offFixDesc.contains("Base:"))

        // Once the fix card is done, needsRestart turns true and restartCards makes a fresh prod rollout card asking approve single PR.
        let afterFixBoard = board + [
            FeatureCard(id: "CF-52", project: "Shop", feature: "Rodapé novo", seen: SeenCard(title: "Fix footer", shortLink: "f1", stage: .done, started: true)),
        ]
        var afterFixDisp = dispatcher
        afterFixDisp.cards["CF-52"] = CardState(shortLink: "f1", repo: "owner/repo", phase: .done)
        _ = book.look(afterFixBoard, dispatcher: afterFixDisp)
        #expect(book.deliverables[0].needsRestart)
        let restarted = restartCards(book.deliverables[0], fix: "CF-52", project: "Shop", settings: nil, repos: ["owner/repo"], main: "owner/repo")
        #expect(restarted.count == 1)
        #expect(restarted[0].stage == .prod)
        #expect(restarted[0].desc.contains("approve single PR"))
    }

    @Test("AC3 createStageFix usa stageFixBranch") func createStageFixUsesStageFixBranch() throws {
        let lines = try sourceLines("Sources/CherryFlow/AppModel.swift")
        let start = try #require(lines.firstIndex { $0.contains("func createStageFix(") })
        let body = lines[start..<min(start + 15, lines.count)].joined(separator: "\n")
        #expect(body.contains("stageFixBranch(d)"))
        #expect(!body.contains("$0.kind == .local"))
    }

    @Test("AC4 catálogo SinglePRRollout em pt-BR e sem texto fora do catálogo") func localizationAndCatalog() throws {
        let catalogURL = packageRoot.appendingPathComponent("Sources/CherryFlow/Resources/SinglePRRollout.xcstrings")
        let data = try Data(contentsOf: catalogURL)
        #expect(catalogProblems(data) == [])
        let strings = try #require((try JSONSerialization.jsonObject(with: data) as? [String: Any])?["strings"] as? [String: Any])
        #expect(try catalogStrings()["SinglePRRollout"]?["probe"].flatMap { plainValue($0, "pt-BR") } == "Português (Brasil)")

        // Every coreText key in SinglePRRollout.swift must exist in SinglePRRollout.xcstrings.
        let coreKeys = sourceLiterals(try sourceLines("Sources/CherryCore/SinglePRRollout.swift"))
            .filter { $0.call == "coreText" && $0.argument == 0 && $0.label == nil }.map(\.text)
        #expect(!coreKeys.isEmpty)
        for key in coreKeys { #expect(strings[key] != nil, "\(key) missing from SinglePRRollout.xcstrings") }

        // Every SinglePRRollout key used in TestPanel.swift and AppModel+SinglePR14.swift must exist in SinglePRRollout.xcstrings.
        for file in ["Sources/CherryFlow/TestPanel.swift", "Sources/CherryFlow/AppModel+SinglePR14.swift"] {
            let text = try sourceLines(file).joined(separator: "\n")
            for m in text.matches(of: /(?:Text|String)\((?:localized:\s*)?"([^"]+)",\s*(?:tableName|table):\s*"SinglePRRollout"/) {
                let key = String(m.1)
                #expect(strings[key] != nil, "\(key) from \(file) missing from SinglePRRollout.xcstrings")
            }
        }

        // PT-BR labels through coreText.
        let pt = try catalogHook("pt-BR")
        let ptChoice = try #require(withCoreText(pt) {
            rolloutChoice(note: greenNote + "\nConflict: owner/repo: a.swift\nReview: owner/repo#12 CHANGES_REQUESTED")
        })
        #expect(ptChoice.checks.first == SinglePRRolloutLine(label: "Checks", value: "owner/repo: verde", isProblem: false))
        #expect(ptChoice.conflicts.first == SinglePRRolloutLine(label: "Conflito", value: "owner/repo: a.swift", isProblem: true))
        #expect(ptChoice.reviews.first == SinglePRRolloutLine(label: "Revisão", value: "owner/repo#12 CHANGES_REQUESTED", isProblem: true))
        #expect(ptChoice.rules.first?.label == "Regras")
        #expect(ptChoice.tasks.first?.label == "Tarefa")

        let ptMerged = try #require(withCoreText(pt) {
            rolloutMerged(note: "Merged: owner/repo#12@def5678\nPinned: owner/repo@def5678")
        })
        #expect(ptMerged.mergedLines == [SinglePRRolloutLine(label: "Mergeado", value: "owner/repo#12@def5678")])
        #expect(ptMerged.pinnedLines == [SinglePRRolloutLine(label: "Commit do deploy", value: "owner/repo@def5678")])

        // Zero unlocalized literals or untranslated sentences in TestPanel.swift, DeliverablesView.swift, and SinglePRRollout.swift.
        for file in ["Sources/CherryFlow/TestPanel.swift", "Sources/CherryFlow/DeliverablesView.swift"] {
            let lines = try sourceLines(file)
            #expect(unlocalizedLiterals(in: lines) == [], "\(file)")
            #expect(untranslatedSentences(in: lines, allow: "Deliverables") == [], "\(file)")
        }
        let coreLines = try sourceLines("Sources/CherryCore/SinglePRRollout.swift")
        #expect(unlocalizedLiterals(in: coreLines) == [])
        #expect(untranslatedSentences(in: coreLines, allow: "SinglePR") == [])
    }

    @Test("AC5 nenhum código do app roda gh pr merge") func appNeverMergesPR() throws {
        let appDir = packageRoot.appendingPathComponent("Sources/CherryFlow")
        let files = try FileManager.default.contentsOfDirectory(at: appDir, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
            + [packageRoot.appendingPathComponent("Sources/CherryCore/SinglePRRollout.swift")]
        for url in files {
            let text = try String(contentsOf: url, encoding: .utf8)
            #expect(!text.contains("gh pr merge"), "\(url.lastPathComponent) must not run gh pr merge")
        }
    }
}
