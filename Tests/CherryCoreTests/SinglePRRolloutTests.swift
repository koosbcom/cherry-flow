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
            "Dispatcher | Sergio ask: Builder is blocked (decision): approve single PR",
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
        let asking = [greenNote, "Dispatcher | Sergio ask: Builder is blocked (decision): approve single PR"]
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

    // MARK: Regression tests for verifier findings F1–F8

    @Test("F1 pergunta ativa do dispatcher descarta rodadas anteriores e single PR changed") func activeAskAndRoundIsolation() throws {
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        // Note alone without a `Dispatcher | Sergio ask:` is not actionable yet.
        #expect(pendingRollout(comments: [TrelloComment(at: t0, text: greenNote)]) == nil)

        // New ask `single PR changed` clears the approval panel even when an earlier round asked `approve single PR`.
        let changedAsk = [
            TrelloComment(at: t0, text: greenNote),
            TrelloComment(at: t0.addingTimeInterval(10), text: "Dispatcher | Sergio ask: Builder is blocked (decision): approve single PR"),
            TrelloComment(at: t0.addingTimeInterval(20), text: "approve owner/repo@abc1234"),
            TrelloComment(at: t0.addingTimeInterval(30), text: "Dispatcher | Sergio ask: Builder is blocked (decision): single PR changed"),
        ]
        #expect(pendingRollout(comments: changedAsk) == nil)

        // Round 2 asking `approve single PR` without a fresh note discards Round 1's stale note.
        let staleRound2 = [
            TrelloComment(at: t0, text: greenNote),
            TrelloComment(at: t0.addingTimeInterval(10), text: "Dispatcher | Sergio ask: Builder is blocked (decision): approve single PR"),
            TrelloComment(at: t0.addingTimeInterval(20), text: "approve owner/repo@abc1234"),
            TrelloComment(at: t0.addingTimeInterval(30), text: "Dispatcher | Sergio ask: Builder is blocked (decision): approve single PR"),
        ]
        #expect(pendingRollout(comments: staleRound2) == nil)

        // Round 2 with a fresh SHA is bound to Round 2's ask; Round 1's approval does not count as sent for Round 2.
        let note2 = greenNote.replacingOccurrences(of: "abc1234", with: "def5678")
        let round2 = [
            TrelloComment(at: t0, text: greenNote),
            TrelloComment(at: t0.addingTimeInterval(10), text: "Dispatcher | Sergio ask: Builder is blocked (decision): approve single PR"),
            TrelloComment(at: t0.addingTimeInterval(20), text: "approve owner/repo@def5678"),
            TrelloComment(at: t0.addingTimeInterval(30), text: note2),
            TrelloComment(at: t0.addingTimeInterval(40), text: "Dispatcher | Sergio ask: Builder is blocked (decision): approve single PR"),
        ]
        let pending = try #require(pendingRollout(comments: round2))
        #expect(pending.ask.at == t0.addingTimeInterval(40))
        #expect(pending.choice.approveAnswer == "approve owner/repo@def5678")
        #expect(!rolloutApprovalSent(comments: round2, for: pending.ask, answer: "approve owner/repo@def5678"))

        // Duplicate cached comments from comments[card] + details[card] do not break active round detection.
        let duplicated = mergedCardComments(round2, round2)
        let pendingDedup = try #require(pendingRollout(comments: duplicated))
        #expect(pendingDedup == pending)
    }

    @Test("F2 e F3 envio valida SHA exibido, janela ativa e rejeita barra de assinatura") func senderValidatesSHAWindowAndSignatureBar() async throws {
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let askAt = t0.addingTimeInterval(10)
        let askComment = TrelloComment(at: askAt, text: "Dispatcher | Sergio ask: Builder is blocked (decision): approve single PR")
        let initialComments = [TrelloComment(at: t0, text: greenNote), askComment]
        let rendered = try #require(pendingRollout(comments: initialComments))
        #expect(rendered.choice.approveAnswer == "approve owner/repo@abc1234")

        // F3: `changes: Ajustar A | B` is rejected by answerProblem (looksSigned) before posting.
        let barProblem = singlePRChangesProblem("Ajustar A | B", window: AnswerWindow(askAt: askAt))
        #expect(barProblem != nil)

        func encodeComments(_ list: [TrelloComment]) throws -> Data {
            struct Action: Encodable {
                struct D: Encodable { var text: String }
                var date: String
                var data: D
            }
            let fmt = ISO8601DateFormatter()
            let actions = list.map { Action(date: fmt.string(from: $0.at), data: .init(text: $0.text)) }
            return try JSONEncoder().encode(actions)
        }
        let openCardJSON = Data(#"{"closed":false,"list":{"name":"Needs you"}}"#.utf8)
        let reader = TrelloReader(boardID: "b1", key: "k", token: "t")
        let writer = TrelloWriter(key: "k", token: "t")
        let activeDispatcher = DispatcherData(cards: [
            "CF-50": CardState(shortLink: "p1", repo: "owner/repo", phase: .asking, askAt: askAt, resumeTo: "building"),
        ])

        // F3: sendChanges with `Ajustar A | B` never posts to Trello.
        let postedForBar = LockedBox(false)
        let barSender = SinglePRRolloutSender(
            reader: reader,
            writer: writer,
            dispatcher: { activeDispatcher },
            web: { req in
                if req.httpMethod == "POST" { postedForBar.set(true) }
                return (200, Data())
            },
            pause: { _ in }
        )
        let barResult = await barSender.sendChanges(card: "CF-50", title: "Prod", text: "Ajustar A | B", expected: rendered, now: askAt)
        guard case .notSent = barResult else { Issue.record("Expected .notSent for signed-looking changes text, got \(barResult)"); return }
        #expect(!postedForBar.get())

        // F2: if comments changed to a new SHA before clicking Approve PR, do NOT post stale or new SHA — return .changed.
        let updatedComments = [
            TrelloComment(at: t0, text: greenNote.replacingOccurrences(of: "abc1234", with: "9999999")),
            askComment,
        ]
        let updatedData = try encodeComments(updatedComments)
        let postedForStale = LockedBox(false)
        let staleSender = SinglePRRolloutSender(
            reader: reader,
            writer: writer,
            dispatcher: { activeDispatcher },
            web: { req in
                if req.httpMethod == "POST" { postedForStale.set(true); return (200, Data()) }
                if req.url?.path.contains("/actions") == true { return (200, updatedData) }
                return (200, openCardJSON)
            },
            pause: { _ in }
        )
        let staleResult = await staleSender.sendApproval(card: "CF-50", title: "Prod", expected: rendered, now: askAt)
        guard case .changed(_, let fresh) = staleResult else { Issue.record("Expected .changed when SHA changed, got \(staleResult)"); return }
        #expect(!postedForStale.get())
        #expect(pendingRollout(comments: fresh)?.choice.approveAnswer == "approve owner/repo@9999999")

        // F2 + F3 happy path: matching SHA and active dispatcher window posts the exact shown approval via AnswerSender.
        let initialData = try encodeComments(initialComments)
        let postedBody = LockedBox<String?>(nil)
        let okSender = SinglePRRolloutSender(
            reader: reader,
            writer: writer,
            dispatcher: { activeDispatcher },
            web: { req in
                if req.httpMethod == "POST" {
                    let body = req.httpBody.flatMap { String(data: $0, encoding: .utf8) }
                    postedBody.set(body)
                    return (200, Data())
                }
                if req.url?.path.contains("/actions") == true { return (200, initialData) }
                return (200, openCardJSON)
            },
            pause: { _ in }
        )
        let okResult = await okSender.sendApproval(card: "CF-50", title: "Prod", expected: rendered, now: askAt)
        guard case .sent(let window) = okResult else { Issue.record("Expected .sent, got \(okResult)"); return }
        #expect(window.askAt == askAt)
        let decodedPost = postedBody.get()?.removingPercentEncoding ?? ""
        #expect(decodedPost == "text=approve owner/repo@abc1234")
    }

    @Test("F4 prod ativo mesmo com dev pendente e restrito ao modo PR único") func prodStageSelectionAndSinglePRModeOnly() {
        var d = Deliverable(id: "d-dev-prod", project: "Shop", feature: "Checkout", name: "Checkout")
        d.singlePR = true
        d.stages = [
            Stage(kind: .dev, environment: "dev", card: "CF-dev"),
            Stage(kind: .prod, environment: "production", defaultEnvironment: true, card: "CF-prod"),
        ]
        d.cards = [
            "CF-dev": SeenCard(title: "Dev stage", shortLink: "d1", stage: .moving, started: true),
            "CF-prod": SeenCard(title: "Prod stage", shortLink: "p1", stage: .needsYou, started: true),
        ]
        // Even while dev is still undecided/pending, prod asking in Needs you is selected.
        #expect(singlePRRolloutStage(for: d)?.card == "CF-prod")

        // When single-PR mode is off, prod is NOT selected (so a Conflict: note cannot trigger the panel).
        d.singlePR = false
        #expect(singlePRRolloutStage(for: d) == nil)
        d.singlePR = nil
        #expect(singlePRRolloutStage(for: d) == nil)
    }

    @Test("F5 revisões em outro comentário da rodada e bloqueio só nos PRs listados") func reviewsAcrossRoundAndListedPRsOnly() throws {
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        // Review in a separate comment of the active round is read and blocks approval for listed PR #12.
        let separateReview = [
            TrelloComment(at: t0, text: greenNote),
            TrelloComment(at: t0.addingTimeInterval(5), text: "Builder | Review: owner/repo#12 CHANGES_REQUESTED"),
            TrelloComment(at: t0.addingTimeInterval(10), text: "Dispatcher | Sergio ask: Builder is blocked (decision): approve single PR"),
        ]
        let blocked = try #require(pendingRollout(comments: separateReview))
        #expect(!blocked.choice.canApprove)
        #expect(blocked.choice.approveAnswer == nil)
        #expect(blocked.choice.reviews == [SinglePRRolloutLine(label: "Review", value: "owner/repo#12 CHANGES_REQUESTED", isProblem: true)])

        // CHANGES_REQUESTED on a different PR number (#99) or another unlisted repo does NOT block approval of #12.
        let otherPR = try #require(rolloutChoice(note: greenNote + "\nReview: owner/repo#99 CHANGES_REQUESTED\nReview: other/repo#12 CHANGES_REQUESTED"))
        #expect(otherPR.canApprove)
        #expect(otherPR.approveAnswer == "approve owner/repo@abc1234")
        #expect(otherPR.reviews.count == 2)
        #expect(otherPR.reviews.allSatisfy { !$0.isProblem })

        // Stale CHANGES_REQUESTED from Round 1 is discarded in Round 2.
        let round2Clean = [
            TrelloComment(at: t0, text: greenNote),
            TrelloComment(at: t0.addingTimeInterval(5), text: "Builder | Review: owner/repo#12 CHANGES_REQUESTED"),
            TrelloComment(at: t0.addingTimeInterval(10), text: "Dispatcher | Sergio ask: Builder is blocked (decision): approve single PR"),
            TrelloComment(at: t0.addingTimeInterval(20), text: "retry"),
            TrelloComment(at: t0.addingTimeInterval(30), text: greenNote),
            TrelloComment(at: t0.addingTimeInterval(40), text: "Dispatcher | Sergio ask: Builder is blocked (decision): approve single PR"),
        ]
        let clean = try #require(pendingRollout(comments: round2Clean))
        #expect(clean.choice.canApprove)
        #expect(clean.choice.reviews.isEmpty)

        // F11: a bare `retry` ends the round. Right after the new ask, with no new note, nothing can be approved.
        let newAsk = TrelloComment(at: t0.addingTimeInterval(40), text: "Dispatcher | Sergio ask: Builder is blocked (decision): approve single PR")
        let noNewNote = Array(round2Clean.prefix(4)) + [newAsk]
        #expect(pendingRollout(comments: noNewNote)?.choice.approveAnswer == nil)
        // Once a new green note arrives, the approve answer uses its SHA and the old CHANGES_REQUESTED no longer blocks.
        let newNote = TrelloComment(at: t0.addingTimeInterval(30), text: greenNote.replacingOccurrences(of: "abc1234", with: "fed9876"))
        let fresh = try #require(pendingRollout(comments: Array(round2Clean.prefix(4)) + [newNote, newAsk]))
        #expect(fresh.choice.approveAnswer == "approve owner/repo@fed9876")
        #expect(fresh.choice.reviews.isEmpty)
    }

    @Test("F6 e F7 nota de deploy mais recente vence Pinned antigo e persiste após concluir") func mergedDeployPrecedenceAndPersistence() throws {
        // F7: latest deploy comment Pinned (def5678) wins over older saved stageNote (abc1234).
        let freshDeploy = try #require(rolloutMerged(
            comments: [
                "Builder | Pinned: owner/repo@abc1234",
                "Builder | Merged: owner/repo#12@def5678",
                "Builder | Link: https://app.example.com\nPinned: owner/repo@def5678",
            ],
            stageNote: "Pinned: owner/repo@abc1234"
        ))
        #expect(freshDeploy.merged == [SinglePRRef(repo: "owner/repo", number: 12, sha: "def5678")])
        #expect(freshDeploy.pinned == ["owner/repo@def5678"])

        // F7 fallback: saved stageNote is used when comments are empty or have no Merged: yet.
        let fallback = try #require(rolloutMerged(
            comments: ["Builder | Pinned: owner/repo@abc1234"],
            stageNote: "Merged: owner/repo#12@def5678\nPinned: owner/repo@def5678"
        ))
        #expect(fallback.pinned == ["owner/repo@def5678"])

        // F6: keepSinglePRProdNote upgrades a passed single-PR prod stage's note with Merged: and latest deploy Pinned:.
        var d = Deliverable(id: "d-merged", project: "Shop", feature: "Checkout", name: "Checkout")
        d.singlePR = true
        var prodStage = Stage(kind: .prod, environment: "production", defaultEnvironment: true, card: "CF-prod")
        prodStage.decided = .approved
        prodStage.note = "Pinned: owner/repo@abc1234"
        d.stages = [prodStage]
        var book = DeliverableBook()
        let saved = book.save(d, board: [], dispatcher: DispatcherData())
        #expect(saved)
        book.keepSinglePRProdNote(
            "d-merged",
            card: "CF-prod",
            comments: ["Builder | Merged: owner/repo#12@def5678", "Builder | Link: https://app.example.com\nPinned: owner/repo@def5678"],
            stageNote: "Builder | Link: https://app.example.com\nPinned: owner/repo@def5678"
        )
        let savedNote = try #require(book.deliverables[0].stages[0].note)
        let reloaded = try #require(rolloutMerged(note: savedNote))
        #expect(reloaded.merged == [SinglePRRef(repo: "owner/repo", number: 12, sha: "def5678")])
        #expect(reloaded.pinned == ["owner/repo@def5678"])
    }

    @Test("F8 PR link valida host github.com e caminho canônico do PR") func prLinkHostAndPathValidation() throws {
        let spoofed = """
        Single PR: owner/repo#12@abc1234
        PR link: https://notgithub.com/owner/repo/pull/12
        Checks: owner/repo: green
        """
        let choice1 = try #require(rolloutChoice(note: spoofed))
        #expect(choice1.prLinks.isEmpty)
        #expect(choice1.link(for: choice1.prs[0]) == URL(string: "https://github.com/owner/repo/pull/12"))

        let queryInjected = """
        Single PR: owner/repo#12@abc1234
        PR link: https://evil.com/r?to=github.com/owner/repo/pull/12
        Checks: owner/repo: green
        """
        let choice2 = try #require(rolloutChoice(note: queryInjected))
        #expect(choice2.prLinks.isEmpty)
        #expect(choice2.link(for: choice2.prs[0]) == URL(string: "https://github.com/owner/repo/pull/12"))

        let userInfoSpoof = """
        Single PR: owner/repo#12@abc1234
        PR link: https://github.com@evil.com/owner/repo/pull/12
        Checks: owner/repo: green
        """
        let choice3 = try #require(rolloutChoice(note: userInfoSpoof))
        #expect(choice3.prLinks.isEmpty)
        #expect(choice3.link(for: choice3.prs[0]) == URL(string: "https://github.com/owner/repo/pull/12"))
    }

    // Round 2 of the verifier.

    private func encodeRolloutComments(_ list: [TrelloComment]) throws -> Data {
        struct Action: Encodable {
            struct D: Encodable { var text: String }
            var date: String
            var data: D
        }
        let fmt = ISO8601DateFormatter()
        return try JSONEncoder().encode(list.map { Action(date: fmt.string(from: $0.at), data: .init(text: $0.text)) })
    }

    @Test("F2 rodada 2: troca de PR com o mesmo SHA e nota alterada entre as leituras não enviam") func approvalChecksWholeSummaryOnLastRead() async throws {
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let askAt = t0.addingTimeInterval(10)
        let ask = TrelloComment(at: askAt, text: "Dispatcher | Sergio ask: Builder is blocked (decision): approve single PR")
        let shown = [TrelloComment(at: t0, text: greenNote), ask]
        let rendered = try #require(pendingRollout(comments: shown))
        let swapped = [TrelloComment(at: t0, text: greenNote.replacingOccurrences(of: "#12", with: "#13").replacingOccurrences(of: "/pull/12", with: "/pull/13")), ask]
        // Same SHA, same answer text, but a different PR: the shown summary no longer matches.
        #expect(pendingRollout(comments: swapped)?.choice.approveAnswer == rendered.choice.approveAnswer)
        #expect(rolloutStillShown(swapped, expected: rendered, requireSameChoice: true) != nil)
        #expect(rolloutStillShown(shown, expected: rendered, requireSameChoice: true) == nil)

        let reader = TrelloReader(boardID: "b1", key: "k", token: "t")
        let writer = TrelloWriter(key: "k", token: "t")
        let dispatcher = DispatcherData(cards: [
            "CF-50": CardState(shortLink: "p1", repo: "owner/repo", phase: .asking, askAt: askAt, resumeTo: "building"),
        ])
        let openCard = Data(#"{"closed":false,"list":{"name":"Needs you"}}"#.utf8)
        let first = try encodeRolloutComments(shown)
        let swappedData = try encodeRolloutComments(swapped)
        let shaChanged = try encodeRolloutComments([TrelloComment(at: t0, text: greenNote.replacingOccurrences(of: "abc1234", with: "9999999")), ask])

        func sender(reads: [Data], posted: LockedBox<Bool>) -> SinglePRRolloutSender {
            let count = LockedBox(0)
            return SinglePRRolloutSender(
                reader: reader, writer: writer, dispatcher: { dispatcher },
                web: { req in
                    if req.httpMethod == "POST" { posted.set(true); return (200, Data()) }
                    if req.url?.path.contains("/actions") == true {
                        let n = count.get(); count.set(n + 1)
                        return (200, reads[min(n, reads.count - 1)])
                    }
                    return (200, openCard)
                },
                pause: { _ in })
        }

        // PR #12 became #13 with the same SHA before the click: nothing is posted.
        let postedSwap = LockedBox(false)
        let swapResult = await sender(reads: [swappedData], posted: postedSwap).sendApproval(card: "CF-50", title: "Prod", expected: rendered, now: askAt)
        guard case .changed = swapResult else { Issue.record("Expected .changed, got \(swapResult)"); return }
        #expect(!postedSwap.get())

        // The note changed between the first check and the read AnswerSender posts after: nothing is posted.
        let postedRace = LockedBox(false)
        let raceResult = await sender(reads: [first, shaChanged], posted: postedRace).sendApproval(card: "CF-50", title: "Prod", expected: rendered, now: askAt)
        guard case .notSent = raceResult else { Issue.record("Expected .notSent, got \(raceResult)"); return }
        #expect(!postedRace.get())
    }

    @Test("F5 rodada 2: review CHANGES_REQUESTED publicada depois da pergunta bloqueia a aprovação") func reviewAfterAskBlocks() throws {
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let ask = TrelloComment(at: t0.addingTimeInterval(10), text: "Dispatcher | Sergio ask: Builder is blocked (decision): approve single PR")
        let comments = [
            TrelloComment(at: t0, text: greenNote),
            ask,
            TrelloComment(at: t0.addingTimeInterval(20), text: "Builder | Review: owner/repo#12 CHANGES_REQUESTED"),
        ]
        let pending = try #require(pendingRollout(comments: comments))
        #expect(pending.ask.at == ask.at)
        #expect(!pending.choice.canApprove)
        #expect(pending.choice.approveAnswer == nil)
        #expect(pending.choice.reviews == [SinglePRRolloutLine(label: "Review", value: "owner/repo#12 CHANGES_REQUESTED", isProblem: true)])

        // A later review of an unlisted PR stays informative.
        let other = comments.dropLast() + [TrelloComment(at: t0.addingTimeInterval(20), text: "Builder | Review: owner/repo#99 CHANGES_REQUESTED")]
        #expect(pendingRollout(comments: Array(other))?.choice.canApprove == true)
    }

    @Test("F6 rodada 2: dois repos com um Pinned por comentário persistem os dois pins") func twoReposPinsPersist() throws {
        let comments = [
            "Builder | Merged: owner/repo#12@def5678\nMerged: other/app#4@aaa1111",
            "Builder | Pinned: owner/repo@def5678",
            "Builder | Link: https://app.example.com\nPinned: other/app@aaa1111",
        ]
        let stageNote = "Builder | Link: https://app.example.com\nPinned: other/app@aaa1111"
        let inMemory = try #require(rolloutMerged(comments: comments, stageNote: stageNote))
        #expect(Set(inMemory.pinned) == ["owner/repo@def5678", "other/app@aaa1111"])
        #expect(rolloutMergedComplete(inMemory))

        var d = Deliverable(id: "d-two", project: "Shop", feature: "Checkout", name: "Checkout")
        d.singlePR = true
        var prod = Stage(kind: .prod, environment: "production", defaultEnvironment: true, card: "CF-prod")
        prod.decided = .approved
        d.stages = [prod]
        var book = DeliverableBook()
        let savedTwo = book.save(d, board: [], dispatcher: DispatcherData())
        #expect(savedTwo)
        book.keepSinglePRProdNote("d-two", card: "CF-prod", comments: comments, stageNote: stageNote)
        // Reopening reads only the kept note: both deploy commits are still there.
        let keptNote = try #require(book.deliverables[0].stages[0].note)
        let reopened = try #require(rolloutMerged(note: keptNote))
        #expect(Set(reopened.pinned) == ["owner/repo@def5678", "other/app@aaa1111"])
        #expect(reopened.merged.count == 2)
        #expect(rolloutMergedComplete(reopened))

        // One repo still without a pin: not complete, so the app reads the comments again later.
        let partial = try #require(rolloutMerged(comments: Array(comments.prefix(2)), stageNote: nil))
        #expect(!rolloutMergedComplete(partial))
    }

    @Test("F9 com dev e prod aguardando, a segunda rejeição não sobrescreve a correção ativa") func secondRejectionRefusedWhileFixActive() throws {
        var d = Deliverable(id: "d-fix", project: "Shop", feature: "Checkout", name: "Checkout")
        d.singlePR = true
        d.stages = [
            Stage(kind: .dev, environment: "dev", card: "CF-dev"),
            Stage(kind: .prod, environment: "production", defaultEnvironment: true, card: "CF-prod"),
        ]
        var book = DeliverableBook()
        let savedFix = book.save(d, board: [], dispatcher: DispatcherData())
        #expect(savedFix)
        #expect(!book.deliverables[0].hasActiveFix)
        let first = book.rejectStage("d-fix", text: "Dev breaks the footer", stage: .dev, now: noon)
        #expect(first)
        #expect(book.deliverables[0].hasActiveFix)
        let second = book.rejectStage("d-fix", text: "Prod PR needs a rename", stage: .prod, now: noon)
        #expect(!second)
        #expect(book.deliverables[0].complaint?.text == "Dev breaks the footer")
        #expect(book.deliverables[0].stages[1].decided == nil)
    }

    // Round 3 (decider).

    @Test("F5 rodada 3: Review em comentário próprio entre a resposta e a nova pergunta continua na rodada") func reviewCommentAfterAnswerStaysInRound() throws {
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let ask = "Dispatcher | Sergio ask: Builder is blocked (decision): approve single PR"
        let comments = [
            TrelloComment(at: t0, text: greenNote),
            TrelloComment(at: t0.addingTimeInterval(10), text: ask),
            TrelloComment(at: t0.addingTimeInterval(20), text: "approve owner/repo@abc1234"),
            TrelloComment(at: t0.addingTimeInterval(30), text: "Review: owner/repo#12 CHANGES_REQUESTED"),
            TrelloComment(at: t0.addingTimeInterval(40), text: greenNote),
            TrelloComment(at: t0.addingTimeInterval(50), text: ask),
        ]
        let pending = try #require(pendingRollout(comments: comments))
        #expect(pending.choice.reviews == [SinglePRRolloutLine(label: "Review", value: "owner/repo#12 CHANGES_REQUESTED", isProblem: true)])
        #expect(pending.choice.approveAnswer == nil)
        #expect(!pending.choice.canApprove)

        // The same review on a PR number not listed for approval does not block.
        var other = comments
        other[3] = TrelloComment(at: t0.addingTimeInterval(30), text: "Review: owner/repo#99 CHANGES_REQUESTED")
        let unblocked = try #require(pendingRollout(comments: other))
        #expect(unblocked.choice.reviews.count == 1)
        #expect(unblocked.choice.approveAnswer == "approve owner/repo@abc1234")
    }

    @Test("F2 rodada 3: Checks vermelho depois da pergunta ativa tira a resposta de aprovação") func redChecksAfterAskWin() throws {
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let comments = [
            TrelloComment(at: t0, text: greenNote),
            TrelloComment(at: t0.addingTimeInterval(10), text: "Dispatcher | Sergio ask: Builder is blocked (decision): approve single PR"),
            TrelloComment(at: t0.addingTimeInterval(20), text: "Builder | Checks: owner/repo: red"),
        ]
        let pending = try #require(pendingRollout(comments: comments))
        #expect(pending.choice.approveAnswer == nil)
        #expect(!pending.choice.canApprove)
        #expect(pending.choice.checks == [SinglePRRolloutLine(label: "Checks", value: "owner/repo: red", isProblem: true)])

        // A conflict posted after the question also wins over the older clean note.
        let conflict = Array(comments.dropLast()) + [TrelloComment(at: t0.addingTimeInterval(20), text: "Builder | Conflict: owner/repo: Footer.swift")]
        #expect(pendingRollout(comments: conflict)?.choice.approveAnswer == nil)
    }

    @Test("F10 nota CRLF mantém Link e Steps ao reescrever Merged e Pinned") func crlfNoteKeepsOtherLines() throws {
        let note = "Builder | Link: https://app.example.com\r\nSteps: open the footer\r\nPinned: owner/repo@def5678"
        let kept = try #require(mergedProdNote(stageNote: note, comments: ["Builder | Merged: owner/repo#12@def5678", note]))
        #expect(kept.contains("Builder | Link: https://app.example.com"))
        #expect(kept.contains("Steps: open the footer"))
        let view = try #require(rolloutMerged(note: kept))
        #expect(view.merged == [SinglePRRef(repo: "owner/repo", number: 12, sha: "def5678")])
        #expect(view.pinned == ["owner/repo@def5678"])
        #expect(kept.components(separatedBy: "Pinned:").count == 2)
    }
}

private final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ value: T) { self.value = value }
    func get() -> T { lock.withLock { value } }
    func set(_ next: T) { lock.withLock { value = next } }
}
