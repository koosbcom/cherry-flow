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
/// but only when that line names one of the project's repos, ignoring case, and then spelled as configured,
/// so its clone and history are found. Any other `Repo:` line counts as no repo.
func chatCardRepo(_ task: TaskItem, desc: String, projectRepos: Set<String>) -> String? {
    if let repo = task.repo { return repo }
    guard let line = repoLine(desc) else { return nil }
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

/// The material for one project: only its cards, and only the clones and history of repos its cards name.
/// `projectRepos` are the GitHub `owner/name` repos configured for the project.
/// A selected card from another project is dropped.
public func chatMaterial(
    project: String,
    projectRepos: Set<String>,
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
    let repos = Set(own.compactMap { chatCardRepo($0, desc: descs[$0.id] ?? "", projectRepos: projectRepos) })
    let cards = own.map { task in
        ChatCard(
            id: task.id,
            title: chatCardTitle(task),
            list: task.list,
            repo: chatCardRepo(task, desc: descs[task.id] ?? "", projectRepos: projectRepos),
            pr: task.pr,
            desc: descs[task.id] ?? "",
            comments: (comments[task.id] ?? []).map { ChatComment(at: $0.at, text: $0.text) },
            shortLink: task.shortLink.isEmpty ? nil : task.shortLink
        )
    }
    return ChatMaterial(
        project: project,
        cards: cards,
        selected: selected.flatMap { id in own.contains { $0.id == id } ? id : nil },
        repoFolders: repoFolders.filter { repos.contains($0.key) },
        history: history.filter { repos.contains($0.key) },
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
    /// Hand the answer to the app's outbox (`AppModel.answer`), which queues it with Undo.
    case outbox(card: String, text: String)
    /// Nothing is sent, for this reason.
    case refused(String)
}

/// The way a write is sent: its `chatRequest`, the outbox for an answer, or a refusal when the list is not on the board.
public func chatDispatch(_ write: ChatWrite, lists: [ListKind: String]) -> ChatDispatch {
    if case .start(let card) = write { return .start(card: card) }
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
    struct C: Decodable { struct R: Decodable { var business: String? }; var repos: [String: R]? }
    guard let c = try? JSONDecoder().decode(C.self, from: config) else { return [:] }
    return (c.repos ?? [:]).compactMapValues { $0.business?.trimmingCharacters(in: .whitespaces).lowercased() }
}

/// The repos a project's cards may name: those its tracked cards or Add project… use; served repos whose configured
/// `business` is this project's; and served repos with no business. A repo another project claims is never this one's.
/// The project's business is resolved once among `businesses`' values and `configBusinesses` (config.json's `wip`):
/// an exact lower-cased match wins over the plural fallback (`Shops` → `shop`), so `Shop` and `Shops` stay apart.
public func chatProjectRepos(project: String, tasks: [TaskItem], served: Set<String>, added: Set<String>, addedByOthers: Set<String>,
                             businesses: [String: String] = [:], configBusinesses: Set<String> = []) -> Set<String> {
    let own = Set(tasks.filter { $0.project == project }.compactMap(\.repo)).union(added)
    let others = Set(tasks.filter { $0.project != project }.compactMap(\.repo)).union(addedByOthers).subtracting(own)
    let allBusinesses = Set(businesses.values).union(configBusinesses.map { $0.lowercased() })
    let n = project.trimmingCharacters(in: .whitespaces).lowercased()
    let currentBusiness = allBusinesses.contains(n) ? n : allBusinesses.sorted().first { n == $0 + "s" }
    let configured = served.filter { repo in
        guard !others.contains(repo) else { return false }
        guard let business = businesses[repo] else { return true }
        return business == currentBusiness
    }
    return own.union(configured)
}
