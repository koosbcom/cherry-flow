import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// Every decision the Mac app makes for the chat, kept here so `swift test` covers it: which screen and id
// the agent is told, which material it gets, what a card looked like at Apply, how each write is sent,
// and whether a decision answer really went out. The app only calls these.

/// The app's six screens, by the names the app shows (`Screen` in the app).
public enum ChatAppScreen: String, CaseIterable, Sendable {
    case overview = "Overview", decisions = "Decisions", board = "Board", deliverables = "Deliverables", backlog = "Backlog", discarded = "Discarded"
}

/// What the agent is told about the screen: the one id that screen shows, and no other.
public func chatContext(
    screen: ChatAppScreen,
    project: String?,
    openTask: String?,
    pickedDecision: String?,
    pickedDeliverable: String?
) -> ChatScreenContext {
    var context = ChatScreenContext(screen: screen.rawValue, project: project)
    switch screen {
    case .board, .backlog, .discarded: context.card = openTask
    case .decisions: context.decisionCard = pickedDecision
    case .deliverables: context.deliverable = pickedDeliverable
    case .overview: break
    }
    return context
}

/// The card's title as it stands on the board, so a change to any part of it shows at Apply.
/// Falls back to `[project] title` only when the board title is unknown.
func chatCardTitle(_ task: TaskItem) -> String {
    task.name.isEmpty ? "[\(task.project)] \(task.title)" : task.name
}

/// The card's repo: the dispatcher's, else the card's own `Repo:` line (a card the dispatcher has not picked up),
/// when its header names a repo the project uses or an unassigned dispatcher repo, ignoring case.
func chatCardRepo(_ task: TaskItem, desc: String, projectRepos: Set<String>) -> String? {
    if let repo = task.repo { return repo }
    guard let line = repoLine(cardMetadataHeader(withoutProjectRulesBlock(desc))) else { return nil }
    let wanted = line.lowercased()
    return projectRepos.sorted().first { $0.lowercased() == wanted }
}

/// What a card looks like now, to compare at Apply with what was checked. Nil without a card.
/// The open ask is kept only while the decision can be answered (`.yes`).
public func cardSnapshot(task: TaskItem?, desc: String, decision: Decision?) -> CardSnapshot? {
    guard let task else { return nil }
    return CardSnapshot(
        card: task.id,
        shortLink: task.shortLink,
        title: chatCardTitle(task),
        desc: desc,
        list: task.list,
        openAskAt: CardSnapshot.openAskAt(for: decision),
        openAsk: CardSnapshot.openAsk(for: decision)
    )
}

/// The material for one project: its cards and the clones and history of its repositories.
/// A selected card from another project is dropped.
public func chatMaterial(
    project: String,
    projectRepos: Set<String>,
    unassignedRepos: Set<String> = [],
    tasks: [TaskItem],
    descs: [String: String],
    comments: [String: [TrelloComment]],
    repoFolders: [String: URL],
    history: [String: String],
    vault: URL?,
    claude: URL,
    support: URL,
    selected: String?
) -> ChatMaterial {
    let own = tasks.filter { $0.project == project }
    let eligibleRepos = projectRepos.union(unassignedRepos)
    let waits = CardWaits(tasks)
    let named = { (t: TaskItem) in "\(t.reference) (\(t.list.rawValue))" }
    let cards = own.map { task in
        var card = ChatCard(
            id: task.id,
            title: chatCardTitle(task),
            list: task.list,
            repo: chatCardRepo(task, desc: descs[task.id] ?? "", projectRepos: eligibleRepos),
            pr: task.pr,
            desc: descs[task.id] ?? "",
            comments: (comments[task.id] ?? []).map { ChatComment(at: $0.at, text: $0.text) },
            shortLink: task.shortLink.isEmpty ? nil : task.shortLink
        )
        if let wait = waits.wait(for: task) {
            card.waitingFor = wait.on.map(named)
            card.blockedBy = wait.roots.map(named)
        }
        return card
    }
    let readableRepos = Set(projectRepos.union(cards.compactMap(\.repo)).map { $0.lowercased() })
    return ChatMaterial(
        project: project,
        cards: cards,
        selected: selected.flatMap { id in own.contains { $0.id == id } ? id : nil },
        projectRepos: projectRepos.sorted(),
        unassignedRepos: unassignedRepos.filter { !readableRepos.contains($0.lowercased()) }.sorted(),
        repoFolders: repoFolders.filter { readableRepos.contains($0.key.lowercased()) },
        history: history.filter { readableRepos.contains($0.key.lowercased()) },
        vault: vault,
        claude: claude,
        support: support
    )
}

/// How one chat write leaves the app.
public enum ChatDispatch: Equatable {
    /// Send this request to CherryAgent.
    case request(URLRequest)
    case start(card: String)
    case changeModel(card: String, before: ChatBuilderModel, model: String)
    /// Hand the answer to the app's outbox (`AppModel.answer`), which queues it with Undo.
    case outbox(card: String, text: String)
    /// Nothing is sent, for this reason.
    case refused(String)
}

/// The way a write is sent: its `chatRequest`, the outbox for an answer, or a refusal when the list is not on the board.
public func chatDispatch(_ write: ChatWrite, lists: [ListKind: String]) -> ChatDispatch {
    if case .start(let card) = write { return .start(card: card) }
    if case .changeModel(let card, let before, let model) = write { return .changeModel(card: card, before: before, model: model) }
    if case .answer(let card, let text) = write { return .outbox(card: card, text: text) }
    if let request = chatRequest(write, lists: lists) { return .request(request) }
    switch write {
    case .move(_, let list), .create(let list, _, _):
        return .refused("The \(list.rawValue) list is not on the board.")
    default:
        return .refused("This change could not be turned into a request.")
    }
}

/// What happened to a decision answer the chat handed to the outbox.
public enum ChatAnswerEvent: Equatable, Sendable {
    /// The outbox took it and will send it in 5 seconds unless undone.
    case queued
    /// The outbox did not take it.
    case notQueued(String)
    /// The user pressed Undo.
    case undone
    /// It is on the card.
    case sent
    /// Sending it failed.
    case notSent(String)
}

/// The state a chat answer item takes for an event, and a line to show beside it.
public struct ChatAnswerOutcome: Equatable, Sendable {
    public var state: ChatProposalState
    public var note: String?

    public init(state: ChatProposalState, note: String? = nil) {
        self.state = state
        self.note = note
    }
}

/// Only `.sent` makes an answer applied, so an item never shows as applied with nothing sent.
public func chatAnswerOutcome(_ event: ChatAnswerEvent) -> ChatAnswerOutcome {
    switch event {
    case .queued: ChatAnswerOutcome(state: .applying, note: "Sending in 5 seconds. Undo is in the outbox.")
    case .sent: ChatAnswerOutcome(state: .applied)
    case .undone: ChatAnswerOutcome(state: .failed("Undone. Nothing was sent."))
    case .notQueued(let reason), .notSent(let reason): ChatAnswerOutcome(state: .failed(reason))
    }
}

extension ChatSession {
    /// Applies an answer event to the newest `applying` decision answer for `card` (its id or short link)
    /// and saves the proposals. False, with nothing changed, when no such item exists.
    @discardableResult
    public mutating func settle(card: String, event: ChatAnswerEvent) -> Bool {
        for t in turns.indices.reversed() {
            for i in turns[t].proposals.indices.reversed() {
                let item = turns[t].proposals[i]
                guard item.proposal.kind == .answerDecision, item.state == .applying else { continue }
                let ids = [item.proposal.card, item.checked.snapshot?.card, item.checked.snapshot?.shortLink].compactMap { $0 }
                guard ids.contains(card) else { continue }
                let outcome = chatAnswerOutcome(event)
                guard outcome.state != item.state || outcome.note != item.note else { return true }
                turns[t].proposals[i].state = outcome.state
                turns[t].proposals[i].note = outcome.note
                if let store {
                    do {
                        try store.save(turns.flatMap(\.proposals))
                    } catch {
                        problem = "Could not save chat proposals: \(error.localizedDescription)"
                    }
                }
                return true
            }
        }
        return false
    }
}

/// The `claude` the chat runs, or why it can't: not found, or `claudeReady`'s reason.
public enum ChatClaude: Equatable, Sendable {
    case ready(URL)
    case problem(String)
}

/// Checks the `claude` at `path` (from `findClaude`) by its `--version` and `--help`, as `claudeReady` needs.
/// Runs nothing when no path was found.
public func chatClaude(at path: String?, run: any CommandRunner, in dir: URL) -> ChatClaude {
    guard let path else { return .problem("Claude Code was not found. Install it, then ask again.") }
    let version = run.run([path, "--version"], in: dir)
    let help = run.run([path, "--help"], in: dir)
    if let reason = claudeReady(versionOutput: version.out, helpOutput: help.out) { return .problem(reason) }
    return .ready(URL(fileURLWithPath: path))
}

/// The runner the chat hands to `ChatSession.ask`: before each launch it checks the executable being launched
/// (`args[0]`) with `chatClaude`, so a `claude` replaced since the last turn is checked again. A refused launch
/// fails with `claudeReady`'s reason, which `ask` shows as its problem.
public struct ChatReadyRunner: CommandRunner {
    public var inner: any CommandRunner
    public init(_ inner: any CommandRunner) { self.inner = inner }
    public func run(_ args: [String], in dir: URL) -> CommandResult {
        guard let executable = args.first else { return inner.run(args, in: dir) }
        if case .problem(let reason) = chatClaude(at: executable, run: inner, in: dir) {
            return CommandResult(status: 1, out: "", err: reason)
        }
        return inner.run(args, in: dir)
    }
}

/// Each config.json repo's `business`, lower-cased; repos without one are left out.
public func configRepoBusinesses(config: Data) -> [String: String] {
    decodedConfigRepoBusinesses(config: config) ?? [:]
}

func decodedConfigRepoBusinesses(config: Data) -> [String: String]? {
    struct C: Decodable { struct R: Decodable { var business: String? }; var repos: [String: R]? }
    guard let repos = (try? JSONDecoder().decode(C.self, from: config))?.repos else { return nil }
    return repos.compactMapValues { $0.business?.trimmingCharacters(in: .whitespaces).lowercased() }
}

/// Repos a project can name, including unassigned dispatcher options used by feature planning.
public func chatProjectRepos(project: String, tasks: [TaskItem], served: Set<String>, added: Set<String>, addedByOthers: Set<String>,
                             businesses: [String: String] = [:], configBusinesses: Set<String> = []) -> Set<String> {
    let repos = chatRepoContext(project: project, tasks: tasks, served: served, added: added, addedByOthers: addedByOthers,
                                businesses: businesses, configBusinesses: configBusinesses)
    return repos.project.union(repos.unassigned)
}

/// Repos linked by cards or configuration, and unassigned dispatcher options that require project evidence.
public func chatRepoContext(project: String, tasks: [TaskItem], served: Set<String>, added: Set<String>, addedByOthers: Set<String>,
                            businesses: [String: String], configBusinesses: Set<String>,
                            keptBusiness: String? = nil) -> (project: Set<String>, unassigned: Set<String>) {
    let own = Set(tasks.filter { $0.project == project }.compactMap(\.repo)).union(added)
    let ownKeys = Set(own.map { $0.lowercased() })
    let others = Set(tasks.filter { $0.project != project }.compactMap(\.repo)).union(addedByOthers)
    let otherKeys = Set(others.map { $0.lowercased() }).subtracting(ownKeys)
    let owners = Dictionary(businesses.sorted { $0.key < $1.key }.map { ($0.key.lowercased(), normalizedBusiness($0.value)) },
                            uniquingKeysWith: { first, _ in first }).filter { !$0.value.isEmpty }
    let allBusinesses = Set(owners.values).union(configBusinesses.map(normalizedBusiness))
    let name = normalizedBusiness(project)
    let matched = allBusinesses.contains(name) ? name : allBusinesses.sorted().first { name == $0 + "s" }
    let kept = keptBusiness.map(normalizedBusiness).flatMap { allBusinesses.contains($0) ? $0 : nil }
    let current = kept ?? matched
    var linked = own
    var unassigned: Set<String> = []
    for repo in served {
        let key = repo.lowercased()
        guard !ownKeys.contains(key), !otherKeys.contains(key) else { continue }
        if let owner = owners[key] {
            if owner == current { linked.insert(repo) }
        } else {
            unassigned.insert(repo)
        }
    }
    return (linked, unassigned)
}
