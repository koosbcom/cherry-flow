import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import CherryCore

@Suite struct ChatAppGlueTests {
    private let claude = URL(fileURLWithPath: "/usr/local/bin/claude")
    private let support = URL(fileURLWithPath: "/tmp/cherry-glue-support", isDirectory: true)

    private func task(
        _ id: String,
        project: String = "Storefront",
        title: String = "Fix checkout totals",
        list: ListKind = .backlog,
        repo: String? = "acme/shop"
    ) -> TaskItem {
        TaskItem(
            id: id, shortLink: "s-\(id)", url: URL(string: "https://example.com/\(id)")!, project: project, title: title,
            topic: nil, list: list, phase: nil, status: "", running: false, stuck: nil, since: nil, lastActivity: nil,
            repo: repo, pr: nil
        )
    }

    private func context(_ screen: ChatAppScreen) -> ChatScreenContext {
        chatContext(screen: screen, project: "Storefront", openTask: "CF-1", pickedDecision: "CF-2", pickedDeliverable: "D-3")
    }

    // MARK: chatContext (S1, S4)

    @Test("S1 Board carries the open card and no other id")
    func boardContext() {
        #expect(context(.board) == ChatScreenContext(screen: "Board", project: "Storefront", card: "CF-1"))
    }

    @Test("S1 Backlog carries the open card and no other id")
    func backlogContext() {
        #expect(context(.backlog) == ChatScreenContext(screen: "Backlog", project: "Storefront", card: "CF-1"))
    }

    @Test("S1 Discarded carries the open card and no other id")
    func discardedContext() {
        #expect(context(.discarded) == ChatScreenContext(screen: "Discarded", project: "Storefront", card: "CF-1"))
    }

    @Test("S3 Decisions carries the picked decision and no other id")
    func decisionsContext() {
        #expect(context(.decisions) == ChatScreenContext(screen: "Decisions", project: "Storefront", decisionCard: "CF-2"))
    }

    @Test("S4 Deliverables carries the picked deliverable and no other id")
    func deliverablesContext() {
        #expect(context(.deliverables) == ChatScreenContext(screen: "Deliverables", project: "Storefront", deliverable: "D-3"))
    }

    @Test("S4 Overview carries no id")
    func overviewContext() {
        #expect(context(.overview) == ChatScreenContext(screen: "Overview", project: "Storefront"))
    }

    @Test("The six screens match the app's names")
    func screenNames() {
        #expect(ChatAppScreen.allCases.map(\.rawValue) == ["Overview", "Decisions", "Board", "Deliverables", "Backlog", "Discarded"])
    }

    // MARK: cardSnapshot

    @Test("cardSnapshot copies title, text, list and the open ask time")
    func snapshotWithOpenAsk() {
        var d = Decision(kind: .other, question: "Which one?")
        let ask = TrelloComment(at: noon, text: "Which one?")
        d.ask = ask
        d.answer = .yes(AnswerWindow(askAt: noon))
        let s = cardSnapshot(task: task("CF-7", list: .needsYou), desc: "The text.", decision: d)
        #expect(s?.card == "CF-7")
        #expect(s?.shortLink == "s-CF-7")
        #expect(s?.title == "[Storefront] Fix checkout totals")
        #expect(s?.desc == "The text.")
        #expect(s?.list == .needsYou)
        #expect(s?.openAskAt == noon)
        #expect(s?.openAsk == ask)
    }

    @Test("cardSnapshot has no ask time when the decision cannot be answered")
    func snapshotWithoutOpenAsk() {
        var d = Decision(kind: .other, question: "Which one?")
        d.ask = TrelloComment(at: noon, text: "Which one?")
        d.answer = .no("Already answered.")
        let s = cardSnapshot(task: task("CF-7"), desc: "", decision: d)
        #expect(s != nil)
        #expect(s?.openAskAt == nil)
        #expect(s?.openAsk == nil)
        #expect(cardSnapshot(task: task("CF-7"), desc: "", decision: nil)?.openAskAt == nil)
    }

    @Test("cardSnapshot is nil without a card")
    func snapshotWithoutCard() {
        #expect(cardSnapshot(task: nil, desc: "x", decision: nil) == nil)
    }

    @Test("A snapshot from cardSnapshot matches the one checked from chatMaterial")
    func snapshotMatchesMaterial() {
        let t = task("CF-7")
        let m = chatMaterial(project: "Storefront", projectRepos: ["acme/shop"], tasks: [t], descs: ["CF-7": "Text."], comments: [:], repoFolders: [:],
                             history: [:], vault: nil, claude: claude, support: support, selected: nil)
        let c = m.cards[0]
        let checked = CardSnapshot(card: c.id, title: c.title, desc: c.desc, list: c.list)
        #expect(staleness(checked, current: cardSnapshot(task: t, desc: "Text.", decision: nil)) == nil)
    }

    @Test("A title change only in its status suffix shows as stale at Apply")
    func snapshotSeesWholeBoardTitle() {
        func board(_ name: String) -> TaskItem {
            let c = card("ab12", name, desc: "Text.")
            return buildSnapshot(trello: [TrelloList(name: "Backlog", cards: [c])], dispatcher: DispatcherData(), t3: nil, now: noon).tasks[0]
        }
        let before = board("[Storefront] Fix totals · to do (priority 1)")
        let after = board("[Storefront] Fix totals · to do (priority 2)")
        #expect(before.title == after.title) // the parsed title cannot tell them apart
        let m = chatMaterial(project: "Storefront", projectRepos: ["acme/shop"], tasks: [before], descs: [before.id: "Text."], comments: [:], repoFolders: [:],
                             history: [:], vault: nil, claude: claude, support: support, selected: nil)
        #expect(m.cards[0].title == "[Storefront] Fix totals · to do (priority 1)")
        let c = m.cards[0]
        let checked = CardSnapshot(card: c.id, title: c.title, desc: c.desc, list: c.list)
        #expect(staleness(checked, current: cardSnapshot(task: before, desc: "Text.", decision: nil)) == nil)
        #expect(staleness(checked, current: cardSnapshot(task: after, desc: "Text.", decision: nil))?.contains("title") == true)
    }

    // MARK: chatMaterial (S3)

    @Test("S3 a card the dispatcher has not picked up keeps its Repo: line's clone and history")
    func materialUsesRepoLine() {
        let untracked = task("CF-5", list: .backlog, repo: nil)
        let other = task("CF-9", project: "Warehouse", repo: nil)
        let m = chatMaterial(
            project: "Storefront",
            projectRepos: ["acme/shop"],
            tasks: [untracked, other],
            descs: ["CF-5": "Type: build\nRepo: acme/shop · Path: x · Spec: none", "CF-9": "Repo: acme/stock"],
            comments: [:],
            repoFolders: ["acme/shop": URL(fileURLWithPath: "/src/shop"), "acme/stock": URL(fileURLWithPath: "/src/stock")],
            history: ["acme/shop": "commit a", "acme/stock": "commit b"],
            vault: nil, claude: claude, support: support, selected: nil
        )
        #expect(m.cards.map(\.repo) == ["acme/shop"])
        #expect(m.repoFolders == ["acme/shop": URL(fileURLWithPath: "/src/shop")])
        #expect(m.history == ["acme/shop": "commit a"])
    }

    @Test("S3 chatMaterial keeps only this project's cards, repos and history")
    func materialIsOneProject() {
        let mine = task("CF-1", repo: "acme/shop")
        let mineNoRepo = task("CF-2", title: "Plan", list: .toDo, repo: nil)
        let other = task("CF-9", project: "Warehouse", title: "Count stock", repo: "acme/stock")
        let comment = TrelloComment(at: noon, text: "Looks stuck.")
        let m = chatMaterial(
            project: "Storefront",
            projectRepos: ["acme/shop"],
            tasks: [mine, other, mineNoRepo],
            descs: ["CF-1": "Shop text.", "CF-9": "Stock text."],
            comments: ["CF-1": [comment], "CF-9": [comment]],
            repoFolders: ["acme/shop": URL(fileURLWithPath: "/src/shop"), "acme/stock": URL(fileURLWithPath: "/src/stock")],
            history: ["acme/shop": "commit a", "acme/stock": "commit b"],
            vault: URL(fileURLWithPath: "/vaults/Storefront"),
            claude: claude,
            support: support,
            selected: "CF-9"
        )
        #expect(m.project == "Storefront")
        #expect(m.cards.map(\.id) == ["CF-1", "CF-2"])
        #expect(m.cards[0] == ChatCard(id: "CF-1", title: "[Storefront] Fix checkout totals", list: .backlog, repo: "acme/shop",
                                        desc: "Shop text.", comments: [ChatComment(at: noon, text: "Looks stuck.")], shortLink: "s-CF-1"))
        #expect(m.cards[1].desc == "")
        #expect(m.repoFolders == ["acme/shop": URL(fileURLWithPath: "/src/shop")])
        #expect(m.history == ["acme/shop": "commit a"])
        #expect(m.vault == URL(fileURLWithPath: "/vaults/Storefront"))
        #expect(m.claude == claude)
        #expect(m.support == support)
        // Another project's card is never the selected one.
        #expect(m.selected == nil)
        // The files the agent reads carry no trace of the other project.
        let files = chatFiles(m)
        #expect(files["CF-1.md"] != nil && files["CF-2.md"] != nil)
        #expect(files["CF-9.md"] == nil)
        #expect(files.count == 3)
        #expect(!files.values.contains { $0.contains("Stock text.") || $0.contains("commit b") })
    }

    @Test("S3 a Repo: line naming another project's repo brings no clone or history")
    func materialRefusesOtherProjectsRepoLine() {
        let untracked = task("CF-5", list: .backlog, repo: nil)
        let m = chatMaterial(
            project: "Storefront",
            projectRepos: ["acme/shop"],
            tasks: [untracked],
            descs: ["CF-5": "Type: build\nRepo: acme/stock · Path: x · Spec: none"],
            comments: [:],
            repoFolders: ["acme/shop": URL(fileURLWithPath: "/src/shop"), "acme/stock": URL(fileURLWithPath: "/src/stock")],
            history: ["acme/shop": "commit a", "acme/stock": "commit b"],
            vault: nil, claude: claude, support: support, selected: nil
        )
        #expect(m.cards.map(\.id) == ["CF-5"])
        #expect(m.cards[0].repo == nil)
        #expect(m.repoFolders["acme/stock"] == nil)
        #expect(m.history["acme/stock"] == nil)
    }

    @Test("A Repo: line matches the project's repos ignoring case, and is spelled as configured (CF-242 F9)")
    func materialRepoLineIgnoresCase() {
        let m = chatMaterial(
            project: "Storefront",
            projectRepos: ["Acme/Shop"],
            tasks: [task("CF-5", repo: nil)],
            descs: ["CF-5": "Repo: acme/shop"],
            comments: [:], repoFolders: [:], history: [:],
            vault: nil, claude: claude, support: support, selected: nil
        )
        #expect(m.cards[0].repo == "Acme/Shop")
    }

    @Test("chatMaterial keeps a selected card of this project")
    func materialKeepsSelected() {
        let m = chatMaterial(project: "Storefront", projectRepos: ["acme/shop"], tasks: [task("CF-1", list: .done)], descs: [:], comments: [:], repoFolders: [:],
                             history: [:], vault: nil, claude: claude, support: support, selected: "CF-1")
        #expect(m.selected == "CF-1")
        #expect(chatFiles(m)["CF-1.md"] != nil)
    }

    // MARK: chatDispatch (S2, S5)

    private let lists: [ListKind: String] = [.toDo: "list-todo", .discarded: "list-discarded"]

    @Test("S2 an edit goes out as the chatRequest request")
    func dispatchEdit() {
        let write = ChatWrite.edit("CF-1", name: nil, desc: "New text.")
        #expect(chatDispatch(write, lists: lists) == .request(chatRequest(write, lists: lists)!))
    }

    @Test("A comment goes out as the chatRequest request")
    func dispatchComment() {
        let write = ChatWrite.comment("CF-1", "Hello.")
        #expect(chatDispatch(write, lists: lists) == .request(chatRequest(write, lists: lists)!))
    }

    @Test("S5 a move and a create go out as their chatRequest requests")
    func dispatchMoveAndCreate() {
        let move = ChatWrite.move("CF-1", .discarded)
        let create = ChatWrite.create(.toDo, title: "[Storefront] New", desc: "Body.")
        #expect(chatDispatch(move, lists: lists) == .request(chatRequest(move, lists: lists)!))
        #expect(chatDispatch(create, lists: lists) == .request(chatRequest(create, lists: lists)!))
    }

    @Test("S3 an answer goes to the outbox")
    func dispatchAnswer() {
        #expect(chatDispatch(.answer("CF-2", "Go with A."), lists: lists) == .outbox(card: "CF-2", text: "Go with A."))
    }

    @Test("A move or create to a list not on the board is refused")
    func dispatchUnknownList() {
        guard case .refused(let why) = chatDispatch(.move("CF-1", .backlog), lists: lists) else {
            Issue.record("expected a refusal"); return
        }
        #expect(why.contains("Backlog"))
        guard case .refused = chatDispatch(.create(.backlog, title: "x", desc: ""), lists: lists) else {
            Issue.record("expected a refusal"); return
        }
    }

    // MARK: chatAnswerOutcome (S3)

    @Test("S3 only sent makes an answer applied")
    func outcomes() {
        #expect(chatAnswerOutcome(.queued) == ChatAnswerOutcome(state: .applying, note: "Sending in 5 seconds. Undo is in the outbox."))
        #expect(chatAnswerOutcome(.sent).state == .applied)
        #expect(chatAnswerOutcome(.undone).state == .failed("Undone. Nothing was sent."))
        #expect(chatAnswerOutcome(.notQueued("No open question.")).state == .failed("No open question."))
        #expect(chatAnswerOutcome(.notSent("Cherry Flow did not answer.")).state == .failed("Cherry Flow did not answer."))
    }

    // MARK: settle (S3)

    private func answerItem(_ id: String, card: String, state: ChatProposalState) -> ChatProposalItem {
        ChatProposalItem(
            checked: CheckedProposal(
                proposal: ChatProposal(id: id, kind: .answerDecision, card: card, after: "Go with A."),
                snapshot: CardSnapshot(card: card, shortLink: "s-\(card)", title: "[Storefront] Pick", desc: "", list: .needsYou)
            ),
            state: state
        )
    }

    private func session(_ turns: [[ChatProposalItem]]) -> ChatSession {
        ChatSession(id: "s", turns: turns.map {
            ChatTurn(question: "q", context: ChatScreenContext(screen: "Decisions"), proposals: $0)
        })
    }

    private func states(_ s: ChatSession) -> [String: ChatProposalState] {
        Dictionary(uniqueKeysWithValues: s.turns.flatMap(\.proposals).map { ($0.id, $0.state) })
    }

    @Test("S3 with two answers on one card only the applying one changes")
    func settleOnlyApplying() {
        var s = session([[answerItem("p1", card: "CF-2", state: .failed("Undone. Nothing was sent."))],
                         [answerItem("p2", card: "CF-2", state: .applying)]])
        let settled = s.settle(card: "CF-2", event: .sent)
        #expect(settled)
        #expect(states(s) == ["p1": .failed("Undone. Nothing was sent."), "p2": .applied])
    }

    @Test("settle picks the newest applying answer for the card")
    func settleNewest() {
        var s = session([[answerItem("p1", card: "CF-2", state: .applying)],
                         [answerItem("p2", card: "CF-2", state: .applying)]])
        let settled = s.settle(card: "CF-2", event: .undone)
        #expect(settled)
        #expect(states(s) == ["p1": .applying, "p2": .failed("Undone. Nothing was sent.")])
    }

    @Test("settle finds the card by its short link too")
    func settleByShortLink() {
        var s = session([[answerItem("p1", card: "CF-2", state: .applying)]])
        let settled = s.settle(card: "s-CF-2", event: .notSent("Cherry Flow did not answer."))
        #expect(settled)
        #expect(states(s) == ["p1": .failed("Cherry Flow did not answer.")])
    }

    @Test("settle on queued keeps the item applying")
    func settleQueued() {
        var s = session([[answerItem("p1", card: "CF-2", state: .applying)]])
        let settled = s.settle(card: "CF-2", event: .queued)
        #expect(settled)
        #expect(states(s) == ["p1": .applying])
        #expect(s.turns[0].proposals[0].note == "Sending in 5 seconds. Undo is in the outbox.")
        // Once sent, the queued line goes.
        let sent = s.settle(card: "CF-2", event: .sent)
        #expect(sent)
        #expect(s.turns[0].proposals[0].state == .applied)
        #expect(s.turns[0].proposals[0].note == nil)
    }

    @Test("S3 settle on an unknown card returns false and changes nothing")
    func settleUnknownCard() {
        var s = session([[answerItem("p1", card: "CF-2", state: .applying)]])
        let before = s
        let settled = s.settle(card: "CF-99", event: .sent)
        #expect(!settled)
        #expect(s == before)
    }

    @Test("S3 a ready or applied answer is left alone")
    func settleLeavesReadyAndApplied() {
        var s = session([[answerItem("p1", card: "CF-2", state: .ready), answerItem("p2", card: "CF-2", state: .applied)]])
        let before = s
        let settled = s.settle(card: "CF-2", event: .notSent("Nope."))
        #expect(!settled)
        #expect(s == before)
    }

    @Test("settle ignores an applying item that is not an answer")
    func settleIgnoresOtherKinds() {
        let comment = ChatProposalItem(
            checked: CheckedProposal(proposal: ChatProposal(id: "p1", kind: .comment, card: "CF-2", after: "Hi."), snapshot: nil),
            state: .applying
        )
        var s = session([[comment]])
        let settled = s.settle(card: "CF-2", event: .sent)
        #expect(!settled)
        #expect(states(s) == ["p1": .applying])
    }

    @Test("settle saves the change to proposals.json")
    func settleSaves() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("glue-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        var s = ChatSession(id: "s", turns: [ChatTurn(question: "q", context: ChatScreenContext(screen: "Decisions"),
                                                       proposals: [answerItem("p1", card: "CF-2", state: .applying)])],
                            support: folder)
        let settled = s.settle(card: "CF-2", event: .sent)
        #expect(settled)
        let saved = try #require(s.store).load()
        #expect(saved.map(\.state) == [.applied])
    }
}

/// Answers `--version` and `--help` with fixed text and records every command.
private final class ClaudeProbe: CommandRunner, @unchecked Sendable {
    var version: String, help: String
    var commands: [[String]] = []
    init(version: String, help: String) { self.version = version; self.help = help }
    func run(_ args: [String], in dir: URL) -> CommandResult {
        commands.append(args)
        return CommandResult(status: 0, out: args.last == "--version" ? version : help, err: "")
    }
}

@Suite struct ChatClaudeTests {
    private let help = "Usage: claude [options]\n  --restricted   Restricted mode\n  -p, --print\n"
    private let dir = URL(fileURLWithPath: "/tmp", isDirectory: true)

    @Test("no claude found names the problem and runs nothing")
    func missing() {
        let probe = ClaudeProbe(version: "2.1.60", help: help)
        guard case .problem(let reason) = chatClaude(at: nil, run: probe, in: dir) else { Issue.record("expected a problem"); return }
        #expect(reason.contains("Claude Code was not found"))
        #expect(probe.commands.isEmpty)
    }

    @Test("an old claude is refused with claudeReady's reason")
    func tooOld() {
        let probe = ClaudeProbe(version: "2.1.52 (Claude Code)", help: help)
        let result = chatClaude(at: "/opt/homebrew/bin/claude", run: probe, in: dir)
        #expect(result == .problem(claudeReady(versionOutput: "2.1.52 (Claude Code)", helpOutput: help)!))
        #expect(probe.commands == [["/opt/homebrew/bin/claude", "--version"], ["/opt/homebrew/bin/claude", "--help"]])
    }

    @Test("a ready claude gives its path")
    func ready() {
        let probe = ClaudeProbe(version: "2.1.60 (Claude Code)", help: help)
        #expect(chatClaude(at: "/opt/homebrew/bin/claude", run: probe, in: dir) == .ready(URL(fileURLWithPath: "/opt/homebrew/bin/claude")))
    }
}

/// Counts the real launches behind a `ChatReadyRunner`.
private final class LaunchProbe: CommandRunner, @unchecked Sendable {
    var version: String
    var commands: [[String]] = []
    init(version: String) { self.version = version }
    func run(_ args: [String], in dir: URL) -> CommandResult {
        commands.append(args)
        switch args.last {
        case "--version": return CommandResult(status: 0, out: version, err: "")
        case "--help": return CommandResult(status: 0, out: "Usage: claude [options]\n  --restricted   Restricted mode\n", err: "")
        default: return CommandResult(status: 0, out: "{}", err: "")
        }
    }
}

@Suite struct ChatReadyRunnerTests {
    private let dir = URL(fileURLWithPath: "/tmp", isDirectory: true)

    @Test("each launch checks the executable it launches, and an old one never runs the chat")
    func refusesOld() {
        let probe = LaunchProbe(version: "2.1.52 (Claude Code)")
        let r = ChatReadyRunner(probe).run(["/w/bin/claude", "-p", "hi"], in: dir)
        #expect(r.status != 0)
        #expect(r.err == claudeReady(versionOutput: "2.1.52 (Claude Code)", helpOutput: "Usage: claude [options]\n  --restricted   Restricted mode\n"))
        #expect(probe.commands == [["/w/bin/claude", "--version"], ["/w/bin/claude", "--help"]])
    }

    @Test("a ready executable is checked again on every launch, then runs")
    func checksEveryLaunch() {
        let probe = LaunchProbe(version: "2.1.60 (Claude Code)")
        let runner = ChatReadyRunner(probe)
        _ = runner.run(["/w/bin/claude", "-p", "one"], in: dir)
        probe.version = "2.1.52"
        let second = runner.run(["/w/bin/claude", "-p", "two"], in: dir)
        #expect(probe.commands.filter { $0.last == "--version" }.count == 2)
        #expect(probe.commands.contains(["/w/bin/claude", "-p", "one"]))
        #expect(!probe.commands.contains(["/w/bin/claude", "-p", "two"]))
        #expect(second.status != 0)
    }
}

extension ChatAppGlueTests {
    @Test("F9 a project may name its own repos and served repos no other project uses")
    func projectRepos() {
        let tasks = [task("1", project: "Storefront", repo: "acme/shop"), task("2", project: "Billing", repo: "acme/bills")]
        let repos = chatProjectRepos(project: "Storefront", tasks: tasks, served: ["acme/shop", "acme/bills", "acme/new", "acme/theirs"],
                                     added: ["acme/added"], addedByOthers: ["acme/theirs"])
        #expect(repos == ["acme/shop", "acme/new", "acme/added"])
    }

    @Test("F9 a repo configured for another business is not the project's, even with no tracked card; its own business's is")
    func configuredOwnership() {
        let tasks = [task("1", project: "Storefront", repo: "acme/shop")]
        let businesses = ["acme/bills": "billing", "acme/shop-api": "storefront"]
        let repos = chatProjectRepos(project: "Storefront", tasks: tasks, served: ["acme/shop", "acme/bills", "acme/shop-api"],
                                     added: [], addedByOthers: [], businesses: businesses)
        #expect(repos == ["acme/shop", "acme/shop-api"])
        #expect(configRepoBusinesses(config: Data(#"{"repos":{"acme/bills":{"business":" Billing "},"acme/x":{}}}"#.utf8)) == ["acme/bills": "billing"])
    }

    @Test("F12 Shop and Shops are separate businesses, and a repo a tracked Shop card claims is never Shops'")
    func pluralBusinesses() {
        let tasks = [task("1", project: "Shop", repo: "acme/shop"), task("2", project: "Shops", list: .backlog, repo: nil)]
        let businesses = ["acme/shop": "shop", "acme/shop-api": "shop", "acme/shops": "shops"]
        let served: Set<String> = ["acme/shop", "acme/shop-api", "acme/shops"]
        let shops = chatProjectRepos(project: "Shops", tasks: tasks, served: served, added: [], addedByOthers: [],
                                     businesses: businesses, configBusinesses: ["shop", "shops"])
        #expect(shops == ["acme/shops"])
        let m = chatMaterial(project: "Shops", projectRepos: shops, tasks: tasks, descs: ["2": "Repo: acme/shop"], comments: [:],
                             repoFolders: ["acme/shop": URL(fileURLWithPath: "/w/shop", isDirectory: true)], history: ["acme/shop": "log"],
                             vault: nil, claude: claude, support: support, selected: nil)
        #expect(m.repoFolders.isEmpty)
        #expect(m.history.isEmpty)
        let shop = chatProjectRepos(project: "Shop", tasks: tasks, served: served, added: [], addedByOthers: [],
                                    businesses: businesses, configBusinesses: ["shop", "shops"])
        #expect(shop == ["acme/shop", "acme/shop-api"])
        // With only `shop` configured, `Shops` still falls back to it.
        #expect(chatProjectRepos(project: "Shops", tasks: [], served: ["acme/shop-api"], added: [], addedByOthers: [],
                                 businesses: ["acme/shop-api": "shop"], configBusinesses: ["shop"]) == ["acme/shop-api"])
    }

    @Test("F9 a Backlog card's Repo: line in other casing gets the configured repo's clone and history")
    func repoLineCasing() {
        let backlog = task("CF-9", list: .backlog, repo: nil)
        let folder = URL(fileURLWithPath: "/w/shop", isDirectory: true)
        let m = chatMaterial(project: "Storefront", projectRepos: ["Acme/Shop"], tasks: [backlog], descs: ["CF-9": "Repo: acme/shop"], comments: [:],
                             repoFolders: ["Acme/Shop": folder], history: ["Acme/Shop": "log"], vault: nil, claude: claude, support: support, selected: nil)
        #expect(m.repoFolders == ["Acme/Shop": folder])
        #expect(m.history == ["Acme/Shop": "log"])
        #expect(m.cards.first?.repo == "Acme/Shop")
    }

    @Test("CF-507 F1 a renamed project retains its configured repos and F2 unassigned repos are options")
    func renamedProjectRepoContext() {
        let repos = chatRepoContext(
            project: "Checkout",
            tasks: [task("CF-1", project: "Billing", repo: "acme/bills")],
            served: ["acme/shop", "acme/bills", "acme/shared"],
            added: [],
            addedByOthers: [],
            businesses: ["acme/shop": "storefront", "acme/bills": "billing"],
            configBusinesses: ["storefront", "billing"],
            keptBusiness: "Storefront"
        )
        #expect(repos.project == ["acme/shop"])
        #expect(repos.unassigned == ["acme/shared"])
    }

    @Test("CF-507 an existing card's repo header gives an unassigned repo a project link")
    func repoNamedByBacklogCard() {
        let folder = URL(fileURLWithPath: "/w/shared", isDirectory: true)
        let material = chatMaterial(project: "Storefront", projectRepos: [], unassignedRepos: ["acme/shared", "acme/spare"],
                                    tasks: [task("CF-1", repo: nil)], descs: ["CF-1": "Repo: acme/shared\n## Notes\nRepo: acme/spare"],
                                    comments: [:], repoFolders: ["acme/shared": folder], history: [:],
                                    vault: nil, claude: claude, support: support, selected: nil)
        #expect(material.unassignedRepos == ["acme/spare"])
        #expect(material.cards.first?.repo == "acme/shared")
        #expect(material.repoFolders == ["acme/shared": folder])
    }

    @Test("CF-507 F3 chatMaterial includes linked clones and history with or without cards")
    func materialCarriesConfiguredProjectRepos() {
        let m = chatMaterial(
            project: "Storefront",
            projectRepos: ["acme/shop-web", "acme/shop-api"],
            unassignedRepos: ["acme/shared"],
            tasks: [task("CF-1", repo: "acme/shop-api")],
            descs: ["CF-1": "Repo: acme/shop-api"],
            comments: [:],
            repoFolders: [
                "acme/shop-api": URL(fileURLWithPath: "/w/shop-api", isDirectory: true),
                "acme/shop-web": URL(fileURLWithPath: "/w/shop-web", isDirectory: true),
                "acme/shared": URL(fileURLWithPath: "/w/shared", isDirectory: true),
                "acme/billing": URL(fileURLWithPath: "/w/billing", isDirectory: true),
            ],
            history: [
                "acme/shop-api": "a1",
                "acme/shop-web": "w1",
                "acme/shared": "s1",
                "acme/billing": "b1",
            ],
            vault: nil,
            claude: claude,
            support: support,
            selected: nil
        )
        #expect(m.projectRepos == ["acme/shop-api", "acme/shop-web"])
        #expect(m.unassignedRepos == ["acme/shared"])
        #expect(m.repoFolders.keys.sorted() == ["acme/shop-api", "acme/shop-web"])
        #expect(m.history.keys.sorted() == ["acme/shop-api", "acme/shop-web"])
        #expect(chatFiles(m).values.contains { $0.contains("w1") })
    }
}
