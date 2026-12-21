import Foundation
import Testing
@testable import CherryCore

@Suite struct ProjectHoverCardTests {
    private func at(_ seconds: Double) -> Date { noon.addingTimeInterval(seconds) }

    @Test("S1 hover card lists rules and the four actions in order") func content() {
        let rules = ProjectRules(release: true, releaseSince: noon, text: "Write commit subjects in English\nKeep PRs small")
        let card = projectHoverCard(project: "Acme", rules: rules, canEdit: true, canCredentials: true)
        #expect(card.project == "Acme")
        #expect(card.lines == ["GitHub release on", "Write commit subjects in English", "Keep PRs small"])
        #expect(card.actions == [.rules, .credentials, .rename, .delete])

        let empty = projectHoverCard(project: "Acme", rules: nil, canEdit: true, canCredentials: true)
        #expect(empty.lines == ["No rules yet"])
        #expect(projectHoverCard(project: "Acme", rules: ProjectRules(), canEdit: true, canCredentials: true).lines == ["No rules yet"])

        let readOnly = projectHoverCard(project: "Acme", rules: rules, canEdit: false, canCredentials: true)
        #expect(readOnly.actions == [.rules, .credentials])
    }

    @Test("S1 credentials action is missing on the sample board") func sampleBoard() {
        let card = projectHoverCard(project: "Acme", rules: nil, canEdit: true, canCredentials: false)
        #expect(card.actions == [.rules, .rename, .delete])
        #expect(!card.actions.contains(.credentials))
        #expect(projectHoverCard(project: "Acme", rules: nil, canEdit: false, canCredentials: false).actions == [.rules])
    }

    @Test("S1 each action maps to its effect for that project") func effects() {
        #expect(projectCardEffect(.credentials, project: "Acme") == .openCredentials("Acme"))
        #expect(projectCardEffect(.rename, project: "Acme") == .rename("Acme"))
        #expect(projectCardEffect(.delete, project: "Acme") == .delete("Acme"))
        #expect(projectCardEffect(.rules, project: "Acme") == .openRules("Acme"))
        #expect(projectCardEffect(.rules, project: "Tiny Blog") == .openRules("Tiny Blog"))
    }

    @Test("S2 a saved release rule shows as on in the card after reload") func reload() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hover-card-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("project-rules.json")
        var rules = ProjectRules()
        rules.setRelease(true, now: noon)
        var book = ProjectRulesBook()
        book["Acme"] = rules
        try book.save(url: url)

        let again = ProjectRulesBook.load(url: url)
        let card = projectHoverCard(project: "Acme", rules: again["Acme"], canEdit: true, canCredentials: true)
        #expect(card.lines == ["GitHub release on"])
        #expect(projectHoverCard(project: "Tiny Blog", rules: again["Tiny Blog"], canEdit: true, canCredentials: true).lines == ["No rules yet"])
    }

    @Test("hover timer: opens after the delay, stays while the pointer is in the card, closes on Escape and after leaving both")
    func timer() {
        #expect(HoverCardTimer.openDelay == 0.4)
        #expect(HoverCardTimer.closeDelay == 0.3)
        var t = HoverCardTimer()
        #expect(!t.isOpen(at: noon))
        #expect(t.nextDeadline == nil)

        t.handle(.enterRow, at: at(0))
        #expect(t.nextDeadline == at(0.4))
        #expect(!t.isOpen(at: at(0.39)))
        #expect(t.isOpen(at: at(0.4)))
        t.tick(at: at(0.4))
        #expect(t.nextDeadline == nil)

        // Row to card: the close is pending while crossing the gap, and entering the card cancels it.
        t.handle(.leaveRow, at: at(1))
        #expect(t.nextDeadline == at(1.3))
        #expect(t.isOpen(at: at(1.2)))
        t.handle(.enterCard, at: at(1.2))
        #expect(t.nextDeadline == nil)
        #expect(t.isOpen(at: at(60)))

        // Back to the row from the card, then out of the row: closes 0.3 s after leaving both.
        t.handle(.enterRow, at: at(61))
        t.handle(.leaveCard, at: at(61.05))
        #expect(t.nextDeadline == nil)
        t.handle(.leaveRow, at: at(62))
        #expect(t.isOpen(at: at(62.29)))
        #expect(!t.isOpen(at: at(62.3)))
        t.tick(at: at(62.3))
        #expect(t.nextDeadline == nil)
        #expect(!t.isOpen(at: at(70)))

        // Escape closes at once, even with the pointer in the card, and nothing reopens it without a new hover.
        t.handle(.enterRow, at: at(100))
        t.handle(.enterCard, at: at(100.5))
        #expect(t.isOpen(at: at(100.5)))
        t.handle(.escape, at: at(101))
        #expect(!t.isOpen(at: at(101)))
        #expect(t.nextDeadline == nil)
        #expect(!t.isOpen(at: at(200)))

        // A click outside and a chosen action close at once too.
        t.handle(.enterRow, at: at(300))
        #expect(t.isOpen(at: at(300.4)))
        t.handle(.clickOutside, at: at(301))
        #expect(!t.isOpen(at: at(301)))
        t.handle(.enterRow, at: at(400))
        t.handle(.enterCard, at: at(400.6))
        t.handle(.actionChosen, at: at(401))
        #expect(!t.isOpen(at: at(401)))
        #expect(t.nextDeadline == nil)
    }

    @Test("a quick pass over the row never opens the card") func quickPass() {
        var t = HoverCardTimer()
        t.handle(.enterRow, at: at(0))
        t.handle(.leaveRow, at: at(0.2))
        #expect(t.nextDeadline == nil)
        #expect(!t.isOpen(at: at(0.4)))
        #expect(!t.isOpen(at: at(5)))

        // Re-entering starts a fresh delay from the new entry.
        t.handle(.enterRow, at: at(1))
        #expect(t.nextDeadline == at(1.4))
        #expect(!t.isOpen(at: at(1.3)))
        #expect(t.isOpen(at: at(1.4)))
    }

    @Test("a missed exit still closes: entering the row again after the close deadline starts over") func lateEvents() {
        var t = HoverCardTimer()
        t.handle(.enterRow, at: at(0))
        t.handle(.leaveRow, at: at(1))
        // No tick arrived; the next event comes long after the close deadline.
        t.handle(.enterRow, at: at(5))
        #expect(!t.isOpen(at: at(5.1)))
        #expect(t.nextDeadline == at(5.4))
        #expect(t.isOpen(at: at(5.4)))
    }

    @Test("closing at once forgets the pointer in the card: the next quick pass never opens it") func closeForgetsCard() {
        for close in [HoverCardEvent.escape, .clickOutside, .actionChosen] {
            var t = HoverCardTimer()
            t.handle(.enterRow, at: at(0))
            t.handle(.enterCard, at: at(0.5))
            t.handle(close, at: at(1))
            // The card vanished under the pointer, so no .leaveCard arrives.
            t.handle(.enterRow, at: at(2))
            t.handle(.leaveRow, at: at(2.2))
            #expect(!t.isOpen(at: at(2.4)), "\(close)")
            #expect(t.nextDeadline == nil, "\(close)")
            // A full hover after that still closes 0.3 s after leaving the row.
            t.handle(.enterRow, at: at(3))
            t.handle(.leaveRow, at: at(4))
            #expect(t.nextDeadline == at(4.3), "\(close)")
            #expect(!t.isOpen(at: at(4.3)), "\(close)")
        }
    }

    @Test("entering the card after it closed changes nothing") func lateEnterCard() {
        var t = HoverCardTimer()
        t.handle(.enterRow, at: at(0))
        t.handle(.leaveRow, at: at(1))
        t.handle(.enterCard, at: at(2))
        #expect(!t.isOpen(at: at(2)))
        #expect(t.nextDeadline == nil)
        t.handle(.enterRow, at: at(3))
        t.handle(.leaveRow, at: at(3.2))
        #expect(!t.isOpen(at: at(3.4)))
        // Entering the card before it opened is ignored too.
        t.handle(.enterRow, at: at(5))
        t.handle(.enterCard, at: at(5.1))
        t.handle(.leaveRow, at: at(5.2))
        #expect(!t.isOpen(at: at(5.4)))
    }

    @Test("a new row entry while the open is pending restarts the delay") func reentryRestartsDelay() {
        var t = HoverCardTimer()
        t.handle(.enterRow, at: at(0))
        // The leave in between was missed.
        t.handle(.enterRow, at: at(0.3))
        let deadline = at(0.3).addingTimeInterval(HoverCardTimer.openDelay)
        #expect(t.nextDeadline == deadline)
        #expect(!t.isOpen(at: at(0.4)))
        #expect(!t.isOpen(at: at(0.69)))
        #expect(t.isOpen(at: deadline))
    }

    @Test("a repeated leave keeps the first close deadline") func repeatedLeave() {
        var t = HoverCardTimer()
        t.handle(.enterRow, at: at(0))
        t.handle(.leaveRow, at: at(1))
        t.handle(.leaveRow, at: at(1.2))
        t.handle(.leaveCard, at: at(1.25))
        #expect(t.nextDeadline == at(1.3))
        #expect(!t.isOpen(at: at(1.3)))
    }

    @Test("CF-427 Delete… sits apart from the common row, which Rules… leads") func destructiveApart() {
        let card = projectHoverCard(project: "Acme", rules: nil, canEdit: true, canCredentials: true)
        #expect(card.commonActions == [.rules, .credentials, .rename])
        #expect(!card.commonActions.contains(.delete))
        #expect(card.destructiveAction == .delete)
        #expect(projectCardEffect(card.destructiveAction!, project: "Acme") == .delete("Acme"))
        // A project the owner cannot edit has no destructive line at all.
        let readOnly = projectHoverCard(project: "Acme", rules: nil, canEdit: false, canCredentials: false)
        #expect(readOnly.commonActions == [.rules])
        #expect(readOnly.destructiveAction == nil)
    }

    @Test("CF-427 the card shows the repo and the active cards when known") func facts() {
        let rules = ProjectRules(text: "Keep PRs small")
        let card = projectHoverCard(project: "Garden", rules: rules, canEdit: true, canCredentials: true,
                                    repos: ["sprout/garden-web"], activeCards: 3)
        #expect(card.facts == [HoverCardFact(kind: .repos, value: "sprout/garden-web", count: 1),
                               HoverCardFact(kind: .activeCards, value: "3", count: 3)])
        #expect(card.lines == ["Keep PRs small"])

        // No active card is still a known count.
        let idle = projectHoverCard(project: "Garden", rules: nil, canEdit: true, canCredentials: true, repos: [], activeCards: 0)
        #expect(idle.facts == [HoverCardFact(kind: .activeCards, value: "0", count: 0)])
    }

    @Test("CF-427 without the data the fact lines stay out") func noFacts() {
        let card = projectHoverCard(project: "Garden", rules: nil, canEdit: true, canCredentials: true)
        #expect(card.facts.isEmpty)
        #expect(projectHoverCard(project: "Garden", rules: nil, canEdit: true, canCredentials: true, repos: [""], activeCards: nil).facts.isEmpty)
    }

    @Test("CF-427 many repos fold into +N more so the card keeps its size") func manyRepos() {
        let repos = ["sprout/a", "sprout/b", "sprout/c", "sprout/d"]
        let card = projectHoverCard(project: "Garden", rules: nil, canEdit: true, canCredentials: true, repos: repos)
        #expect(card.facts == [HoverCardFact(kind: .repos, value: "sprout/a, sprout/b +2 more", count: 4)])
        let two = projectHoverCard(project: "Garden", rules: nil, canEdit: true, canCredentials: true, repos: ["sprout/a", "sprout/b"])
        #expect(two.facts.first?.value == "sprout/a, sprout/b")
    }

    @Test("CF-427 F1 the card names only repos tied to the project, never the served fallback") func reposShown() {
        let repos = [ProjectRepo(repo: "sprout/api", source: .config), ProjectRepo(repo: "sprout/app", source: .added),
                     ProjectRepo(repo: "sprout/site", source: .cards), ProjectRepo(repo: "other/tool", source: .cards)]
        let config = ["sprout/api": "Sprout"]
        #expect(hoverCardRepos(repos, cardRepos: ["Sprout/Site"], configRepos: config, business: "sprout")
                == ["sprout/api", "sprout/app", "sprout/site"])
        // The fallback: a served repo labelled from cards, and no card of the project names it.
        #expect(hoverCardRepos([ProjectRepo(repo: "other/tool", source: .cards)], cardRepos: [], configRepos: [:], business: "sprout") == [])
        // The fallback labelled config.json: a repo in config.json with no business, or another business's.
        let fallback = [ProjectRepo(repo: "shared/tool", source: .config), ProjectRepo(repo: "orchard/web", source: .config)]
        #expect(hoverCardRepos(fallback, cardRepos: [], configRepos: ["orchard/web": "orchard"], business: "sprout") == [])
        #expect(hoverCardRepos(fallback, cardRepos: [], configRepos: [:], business: nil) == [])
        // Its own business's config.json repo, or one its cards name, stays.
        #expect(hoverCardRepos(fallback, cardRepos: ["shared/tool"], configRepos: ["orchard/web": "Orchard"], business: "orchard")
                == ["shared/tool", "orchard/web"])
    }

    /// One board task of `project`, on `list`, with the dispatcher's repo and the card's `Repo:` line.
    private func task(_ id: String, project: String = "Garden", list: ListKind = .building, repo: String? = nil, cardRepo: String? = nil) -> TaskItem {
        var t = TaskItem(id: id, shortLink: id, url: URL(string: "cherryflow://card/\(id)")!, project: project, title: "A task", topic: nil,
                         list: list, phase: nil, status: "", running: false, stuck: nil, since: nil, lastActivity: nil, repo: repo, pr: nil)
        t.cardRepo = cardRepo
        return t
    }

    @Test("CF-427 F2 a new card's Repo: line counts before the dispatcher fills the repo") func cardRepoLine() {
        let tasks = [task("a1", list: .toDo, cardRepo: "example-org/garden"),
                     task("a2", repo: "example-org/api", cardRepo: "example-org/old")]
        #expect(hoverCardCardRepos(tasks) == ["example-org/garden", "example-org/api"])
        // Not served yet, so not among the project's ProjectRepos: the card still names it.
        let repos = hoverCardRepos([], cardRepos: hoverCardCardRepos(tasks), configRepos: [:], business: nil)
        #expect(repos == ["example-org/api", "example-org/garden"])
        let card = projectHoverCard(project: "Garden", rules: nil, canEdit: true, canCredentials: true, repos: repos)
        #expect(card.facts.first?.kind == .repos)
        // Listed once, whatever the capitals.
        #expect(hoverCardRepos([ProjectRepo(repo: "example-org/garden", source: .cards)], cardRepos: ["Example-Org/Garden"],
                               configRepos: [:], business: nil) == ["example-org/garden"])
    }

    @Test("CF-427 F5 an old card does not bring back a repo config.json or Add project… gives to another project") func claimedCardRepo() {
        // projectRepoSources leaves example-org/shared out for Garden, because config.json gives it to Orchard.
        let config = ["example-org/shared": "Orchard"]
        let sources = projectRepoSources(project: "Garden", business: "garden", served: ["example-org/shared", "example-org/garden"],
                                         configRepos: config, projects: [:], cardRepos: ["example-org/shared"])
        #expect(!sources.map(\.repo).contains("example-org/shared"))
        let cards: Set<String> = ["example-org/shared", "example-org/new-site"]
        let repos = hoverCardRepos(sources, cardRepos: cards, configRepos: config, business: "garden")
        #expect(!repos.contains("example-org/shared"))
        // A repo nobody registered yet still counts from the card.
        #expect(repos.contains("example-org/new-site"))
        // Garden's own config.json repo named by a card is kept.
        #expect(hoverCardRepos([], cardRepos: ["example-org/shared"], configRepos: ["example-org/shared": "Garden"], business: "garden")
                == ["example-org/shared"])
        // A repo another project is adding is that project's.
        #expect(hoverCardRepos([], cardRepos: cards, configRepos: [:], business: "garden", addedElsewhere: ["Example-Org/New-Site"])
                == ["example-org/shared"])
    }

    @Test("CF-427 F3 a read board counts zero; an unread one leaves the line out") func activeCount() {
        let tasks = [task("d1", list: .done), task("b1", project: "Orchard", list: .building), task("k1", list: .backlog)]
        #expect(hoverCardActiveCards(tasks, project: "Garden", boardLoaded: true) == 0)
        #expect(hoverCardActiveCards([], project: "Garden", boardLoaded: true) == 0)
        #expect(hoverCardActiveCards(tasks, project: "Garden", boardLoaded: false) == nil)
        let live = tasks + [task("r1", list: .ready), task("n1", list: .needsYou), task("x1", list: .discarded)]
        #expect(hoverCardActiveCards(live, project: "Garden", boardLoaded: true) == 2)
        let zero = projectHoverCard(project: "Garden", rules: nil, canEdit: true, canCredentials: true,
                                    activeCards: hoverCardActiveCards(tasks, project: "Garden", boardLoaded: true))
        #expect(zero.facts == [HoverCardFact(kind: .activeCards, value: "0", count: 0)])
    }

    @Test("CF-427 F4 the card's text grows with every Dynamic Type step, large being 1") func textScale() {
        #expect(hoverCardTextScales.count == 12) // xSmall … accessibility5, as SwiftUI's DynamicTypeSize lists them
        #expect(hoverCardTextScale(step: 3) == 1)
        #expect(zip(hoverCardTextScales, hoverCardTextScales.dropFirst()).allSatisfy { $0 < $1 })
        #expect(hoverCardTextScale(step: 11) > 3)
        #expect(hoverCardTextScale(step: 99) == hoverCardTextScale(step: 11))
        #expect(hoverCardTextScale(step: -1) == hoverCardTextScale(step: 0))
    }

    @Test("CF-427 the card's own text is in the ProjectRules table") func newKeys() throws {
        let url = packageRoot.appendingPathComponent("Sources/CherryFlow/Resources/ProjectRules.xcstrings")
        let root = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        let keys = Set((root?["strings"] as? [String: Any] ?? [:]).keys)
        for key in ["Rules", "Repo", "Repos", "Active cards", "+%lld more"] { #expect(keys.contains(key), "\(key)") }
    }

    @Test("ProjectHoverCard.swift sentences go through coreText") func machineRead() throws {
        let bare = untranslatedSentences(in: try sourceLines("Sources/CherryCore/ProjectHoverCard.swift"), allow: "ProjectRules")
        #expect(bare == [], "\(bare)")
    }

    @Test("CF-500 hover card offers Add repo… when allowed and maps it to its effect") func addRepoAction() {
        let card = projectHoverCard(project: "Orchard", rules: nil, canEdit: true, canCredentials: true, canAddRepo: true)
        #expect(card.actions == [.rules, .credentials, .rename, .addRepo, .delete])
        #expect(card.commonActions == [.rules, .credentials, .rename, .addRepo])
        #expect(card.destructiveAction == .delete)
        #expect(projectCardEffect(.addRepo, project: "Orchard") == .addRepo("Orchard"))

        // Read-only boards still show Add repo… when allowed, without Rename or Delete.
        let readOnly = projectHoverCard(project: "Orchard", rules: nil, canEdit: false, canCredentials: true, canAddRepo: true)
        #expect(readOnly.actions == [.rules, .credentials, .addRepo])

        // Sample board and Other never offer Add repo….
        #expect(canAddRepoToProject("Orchard", sample: false))
        #expect(!canAddRepoToProject("Orchard", sample: true))
        #expect(!canAddRepoToProject("Other", sample: false))
        #expect(!canAddRepoToProject(" other ", sample: false))
        #expect(!projectHoverCard(project: "Other", rules: nil, canEdit: false, canCredentials: true,
                                  canAddRepo: canAddRepoToProject("Other", sample: false)).actions.contains(.addRepo))
    }

    @Test("CF-500 folders and repos added to an existing project appear on its hover card") func addedReposAppearOnHoverCard() {
        var settings = AppSettings()
        settings.models[.builder] = ModelPick(provider: "claudeAgent", model: "opus")
        settings.models[.verifier] = ModelPick(provider: "codex", model: "gpt-x")

        // Existing project with one repo already added.
        var initialSheet = ProjectSheet(name: "Orchard", business: "orchard")
        initialSheet.repos = [SheetRepo(folder: "/w/orchard-api", github: "example-org/orchard-api", createRemote: false,
                                        baseBranch: "main", requireCi: false, needsRequiredCheck: false, t3Project: "t3-api")]
        var step9 = ProjectStep9()
        step9.added = addedProject(from: initialSheet, settings: settings, configPicks: [:])

        func cardRepos(_ projects: [String: ProjectStep9], served: Set<String>) -> [String] {
            let sources = projectRepoSources(project: "Orchard", business: "orchard", served: served,
                                             configRepos: [:], projects: projects, cardRepos: [])
            return hoverCardRepos(sources, cardRepos: [], configRepos: [:], business: "orchard")
        }

        let before = cardRepos(["Orchard": step9], served: ["example-org/orchard-api"])
        #expect(before == ["example-org/orchard-api"])
        let beforeCard = projectHoverCard(project: "Orchard", rules: nil, canEdit: true, canCredentials: true, canAddRepo: true, repos: before)
        #expect(beforeCard.facts == [HoverCardFact(kind: .repos, value: "example-org/orchard-api", count: 1)])

        // Pick a folder containing two repos (a multi-repo folder), detect rows, and merge into the existing project.
        let picked = [DetectedRepo(folder: "/w/orchard-apps", children: [
            DetectedRepo(folder: "/w/orchard-apps/web", github: "example-org/orchard-web", isGit: true),
            DetectedRepo(folder: "/w/orchard-apps/cli", github: "example-org/orchard-cli", isGit: true),
        ])]
        var existing = ExistingProject()
        existing.t3Projects["/w/orchard-apps"] = "t3-apps"
        let newRows = addRepoRows(detected: picked, existing: existing, owner: "example-org")
        #expect(newRows.map(\.github) == ["example-org/orchard-web", "example-org/orchard-cli"])

        step9.added = addedWithNewRepos(newRows, into: step9.added, business: "orchard", wip: 2,
                                        existing: existing, settings: settings, configPicks: [:])
        let served: Set<String> = ["example-org/orchard-api", "example-org/orchard-web", "example-org/orchard-cli"]
        let after = cardRepos(["Orchard": step9], served: served)
        #expect(after == ["example-org/orchard-api", "example-org/orchard-cli", "example-org/orchard-web"])
        let afterCard = projectHoverCard(project: "Orchard", rules: nil, canEdit: true, canCredentials: true, canAddRepo: true, repos: after)
        #expect(afterCard.facts == [HoverCardFact(kind: .repos, value: "example-org/orchard-api, example-org/orchard-cli +1 more", count: 3)])
    }

    @Test("CF-500 F1 plain non-git folders are accepted without git errors, persisted on the project, and shown on the hover card")
    func plainFoldersLinkAndAppearOnHoverCard() throws {
        // Picking a plain folder with no git repo produces plainFolders (not a broken SheetRepo row with "not a git repo").
        let plainOnly = [DetectedRepo(folder: "/w/orchard-notes/", isGit: false)]
        let rows = addRepoRows(detected: plainOnly, existing: ExistingProject(), owner: "example-org")
        let plain = addRepoPlainFolders(detected: plainOnly)
        #expect(rows.isEmpty)
        #expect(plain == ["/w/orchard-notes"])
        #expect(addRepoProblems(rows, project: "Orchard", detected: plainOnly, otherRepos: [:], configRepos: [], configTaken: []).isEmpty)
        #expect(addRepoFolderProblems(plain, project: "Orchard", ownFolders: []).isEmpty)

        // Mixing a plain folder and a multi-repo folder separates git repos from plain folders cleanly.
        let mixed = [
            DetectedRepo(folder: "/w/orchard-notes", isGit: false),
            DetectedRepo(folder: "/w/orchard-apps", children: [
                DetectedRepo(folder: "/w/orchard-apps/web", github: "example-org/orchard-web", isGit: true),
            ]),
        ]
        #expect(addRepoPlainFolders(detected: mixed) == ["/w/orchard-notes"])
        #expect(addRepoRows(detected: mixed, existing: ExistingProject(), owner: "example-org").map(\.github) == ["example-org/orchard-web"])

        // Persist onto ProjectStep9, verify Codable backwards-compatibility, and refuse duplicates.
        var s9 = ProjectStep9()
        s9.folders = mergedProjectFolders(plain, into: s9.folders)
        #expect(projectLinkedFolders(s9) == ["/w/orchard-notes"])
        let encoded = try JSONEncoder().encode(s9)
        let decoded = try JSONDecoder().decode(ProjectStep9.self, from: encoded)
        #expect(projectLinkedFolders(decoded) == ["/w/orchard-notes"])
        let legacy = try JSONDecoder().decode(ProjectStep9.self, from: Data("{}".utf8))
        #expect(projectLinkedFolders(legacy).isEmpty)

        let dup = addRepoFolderProblems(["/w/Orchard-Notes/"], project: "Orchard", ownFolders: projectLinkedFolders(s9), ignoresCase: { _ in true })
        #expect(dup["/w/Orchard-Notes"]?.contains { $0.contains("already one of Orchard's folders") } == true, "\(dup)")

        // Adding more folders merges without dropping existing ones, disambiguates matching basenames, and folds on the hover card.
        s9.folders = mergedProjectFolders(["/w/client/docs", "/w/server/docs"], into: s9.folders)
        let names = hoverCardFolders(projectLinkedFolders(s9))
        #expect(names == ["orchard-notes", "client/docs", "server/docs"])
        let card = projectHoverCard(project: "Orchard", rules: nil, canEdit: true, canCredentials: true, canAddRepo: true,
                                    folders: names)
        #expect(card.facts == [HoverCardFact(kind: .folders, value: "orchard-notes, client/docs +1 more", count: 3)])
    }

    @Test("CF-500 F2 hover allows first association for an unregistered project while preserving Stop building refusal")
    func unregisteredHoverGatePreservesStopBuilding() {
        // Default Settings gate keeps CF-422 behavior (.unregistered); hover gate (allowUnregistered: true) opens.
        #expect(addRepoGate(project: "Orchard", added: nil, configBusiness: nil, sample: false) == .unregistered)
        #expect(addRepoGate(project: "Orchard", added: nil, configBusiness: nil, sample: false, allowUnregistered: true) == .open)

        // Stop building and sample board stay refused even with allowUnregistered: true.
        var stopped = AddedProject(business: "orchard", wip: 2, repos: [:])
        stopped.building = false
        #expect(addRepoGate(project: "Orchard", added: stopped, configBusiness: nil, sample: false, allowUnregistered: true) == .stopped)
        #expect(addRepoGate(project: "Orchard", added: nil, configBusiness: nil, sample: true, allowUnregistered: true) == .sample)

        let firstRow = SheetRepo(folder: "/w/orchard-api", github: "example-org/orchard-api", createRemote: false,
                                 baseBranch: "main", requireCi: false, needsRequiredCheck: false, t3Project: "t3-api")
        let stoppedStart = addRepoStart([firstRow], project: "Orchard", added: stopped, configBusiness: nil, sample: false,
                                        existing: ExistingProject(), allowUnregistered: true)
        #expect(stoppedStart.refusal != nil && stoppedStart.steps.isEmpty)

        let firstStart = addRepoStart([firstRow], project: "Orchard", added: nil, configBusiness: nil, sample: false,
                                      existing: ExistingProject(), allowUnregistered: true)
        #expect(firstStart.refusal == nil && !firstStart.steps.isEmpty)

        // First git repo registration creates AddedProject and appears on the hover card.
        var settings = AppSettings()
        settings.models[.builder] = ModelPick(provider: "claudeAgent", model: "opus")
        settings.models[.verifier] = ModelPick(provider: "codex", model: "gpt-x")
        var s9 = ProjectStep9()
        s9.added = addedWithNewRepos([firstRow], into: nil, business: addedBusinessName("Orchard"), wip: 2,
                                     existing: ExistingProject(), settings: settings, configPicks: [:])
        let sources = projectRepoSources(project: "Orchard", business: "orchard", served: ["example-org/orchard-api"],
                                         configRepos: [:], projects: ["Orchard": s9], cardRepos: [])
        let shown = hoverCardRepos(sources, cardRepos: [], configRepos: [:], business: "orchard")
        #expect(shown == ["example-org/orchard-api"])
    }

    @Test("CF-500 F4 plain folder deduplication and duplicate checks follow volume case sensitivity")
    func plainFoldersVolumeCaseSensitivity() {
        let picked = [
            DetectedRepo(folder: "/vol/Notes", isGit: false),
            DetectedRepo(folder: "/vol/notes", isGit: false),
        ]

        // Case-sensitive volume: Notes and notes are distinct folders everywhere.
        let sensitive: (String) -> Bool = { _ in false }
        let keptSensitive = addRepoPlainFolders(detected: picked, ignoresCase: sensitive)
        #expect(keptSensitive == ["/vol/Notes", "/vol/notes"])
        var s9Sensitive = ProjectStep9()
        s9Sensitive.folders = mergedProjectFolders(["/vol/Notes"], into: nil, ignoresCase: sensitive)
        #expect(addRepoFolderProblems(["/vol/notes"], project: "Orchard",
                                      ownFolders: projectLinkedFolders(s9Sensitive, ignoresCase: sensitive),
                                      ignoresCase: sensitive).isEmpty)
        let exactDup = addRepoFolderProblems(["/vol/Notes/"], project: "Orchard",
                                             ownFolders: projectLinkedFolders(s9Sensitive, ignoresCase: sensitive),
                                             ignoresCase: sensitive)
        #expect(exactDup["/vol/Notes"]?.contains { $0.contains("already one of Orchard's folders") } == true)
        s9Sensitive.folders = mergedProjectFolders(["/vol/notes"], into: s9Sensitive.folders, ignoresCase: sensitive)
        #expect(projectLinkedFolders(s9Sensitive, ignoresCase: sensitive) == ["/vol/Notes", "/vol/notes"])

        // Case-insensitive volume: Notes and notes collapse and flag as duplicate.
        let insensitive: (String) -> Bool = { _ in true }
        let keptInsensitive = addRepoPlainFolders(detected: picked, ignoresCase: insensitive)
        #expect(keptInsensitive == ["/vol/Notes"])
        var s9Insensitive = ProjectStep9()
        s9Insensitive.folders = mergedProjectFolders(["/vol/Notes", "/vol/notes"], into: nil, ignoresCase: insensitive)
        #expect(projectLinkedFolders(s9Insensitive, ignoresCase: insensitive) == ["/vol/Notes"])
        let caseDup = addRepoFolderProblems(["/vol/notes"], project: "Orchard",
                                            ownFolders: projectLinkedFolders(s9Insensitive, ignoresCase: insensitive),
                                            ignoresCase: insensitive)
        #expect(caseDup["/vol/notes"]?.contains { $0.contains("already one of Orchard's folders") } == true)

        // Unmounted volume: path does not exist, so volume case-sensitivity is unknown; saved paths must not collapse
        // when read for the hover card or when merging a folder from another mounted volume.
        let unmountedRoot = "/Volumes/CF500-Unmounted-\(UUID().uuidString)"
        let unmountedA = "\(unmountedRoot)/Notes"
        let unmountedB = "\(unmountedRoot)/notes"
        #expect(!linkedFolderIgnoresCase(unmountedA))
        #expect(!linkedFolderIgnoresCase(unmountedB))
        var s9Unmounted = ProjectStep9()
        s9Unmounted.folders = [unmountedA, unmountedB]
        #expect(projectLinkedFolders(s9Unmounted) == [unmountedA, unmountedB])
        let otherVol = normalizeLinkedFolder(FileManager.default.temporaryDirectory.path)
        s9Unmounted.folders = mergedProjectFolders([otherVol], into: s9Unmounted.folders)
        #expect(projectLinkedFolders(s9Unmounted) == [unmountedA, unmountedB, otherVol])
    }

    @Test("CF-500 F5 renaming a project updates in-flight and open Add repo… targets and stale targets are refused")
    func addRepoTracksProjectRenameAndRefusesStaleProject() {
        // Rename while startAddRepo is still reading folders (no draft yet).
        var reading: String? = "Orchard"
        var draft: RepoDraft? = nil
        renameAddRepoTarget(readingProject: &reading, draft: &draft, from: "orchard", to: "Meadow")
        #expect(reading == "Meadow")
        #expect(draft == nil)

        // Rename of another project leaves this target alone.
        renameAddRepoTarget(readingProject: &reading, draft: &draft, from: "OtherProj", to: "Renamed")
        #expect(reading == "Meadow")

        // Rename while the Add repo… sheet is open before the user confirms Add.
        reading = nil
        draft = RepoDraft(id: "d1", project: "Meadow", folders: ["/w/notes"], created: Date(timeIntervalSince1970: 0))
        renameAddRepoTarget(readingProject: &reading, draft: &draft, from: "meadow", to: "Garden")
        #expect(draft?.project == "Garden")

        // Stale/deleted target is refused before writing; existing sidebar project (including Done-only >7d projects) is allowed.
        #expect(addRepoMissingProjectRefusal("Orchard", knownProjects: ["Garden"]) != nil)
        #expect(addRepoMissingProjectRefusal("Garden", knownProjects: ["garden"]) == nil)
        let sidebarWithOldDoneOnly = ["ArchiveProj", "Garden"]
        #expect(addRepoMissingProjectRefusal("ArchiveProj", knownProjects: sidebarWithOldDoneOnly) == nil)
        #expect(addRepoMissingProjectRefusal("DeletedProj", knownProjects: sidebarWithOldDoneOnly) != nil)
    }
}
