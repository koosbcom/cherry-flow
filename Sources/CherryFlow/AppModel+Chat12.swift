import Foundation
import CherryCore

// Step 12 (CF-242): the chat, kept in the shared model so it survives screen changes until New chat.
// Every decision is a tested CherryCore function (ChatAppGlue): which screen and id the agent is told (`chatContext`),
// what it reads (`chatMaterial`), what a card looked like at Apply (`cardSnapshot`), how a write leaves (`chatDispatch`)
// and how a decision answer settles (`ChatSession.settle`). This file only gathers the inputs and sends the writes.
// The only processes it starts: `claude` through `ChatSession.ask` (and its `--version`/`--help` check, `chatClaude`)
// and `git log` (`chatHistoryArguments`) in each repo clone.

extension AppModel {
    // MARK: Asking

    /// Sends the question with the screen on view. In `--sample` it answers with a canned reply and starts nothing.
    func askChat(_ question: String) async {
        let text = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !chat.working else { return }
        guard let project = chatProject else {
            chat.problem = "Pick a project first, so the agent reads only that project."
            return
        }
        let context = chatContext(screen: ChatAppScreen(rawValue: screen.rawValue) ?? .overview, project: project,
                                  openTask: openTask, pickedDecision: currentDecision?.card?.id, pickedDeliverable: pickedDeliverable)
        let epoch = chatEpoch
        chat.problem = nil
        chat.working = true

        if sample {
            try? await Task.sleep(for: .seconds(1))
            guard epoch == chatEpoch else { return }
            let target = chatTask(context.card ?? context.decisionCard) ?? snapshot.tasks.first { $0.project == project }
            chat.turns.append(SampleChat.turn(question: text, context: context, snapshot: chatCardSnapshot(target)))
            chat.working = false
            chatDraft = ""
            return
        }

        let claude: URL
        switch await chatClaudeReady() {
        case .ready(let url): claude = url
        case .problem(let reason):
            guard epoch == chatEpoch else { return }
            chat.problem = reason
            chat.working = false
            return
        }
        let material = await gatherChatMaterial(project: project, selected: context.card ?? context.decisionCard, claude: claude)
        guard epoch == chatEpoch else { return }

        // `ask` runs on a copy: a class property must not stay borrowed across the await while the panel reads it.
        chatSettlesWhileAsking = []
        var session = chat
        await session.ask(text, context: context, material: material, decisions: snapshot.decisions, run: ProcessRunner())
        guard epoch == chatEpoch else { return }
        for (card, event) in chatSettlesWhileAsking { session.settle(card: card, event: event) }
        chatSettlesWhileAsking = []
        chat = session
        if chat.problem == nil { chatDraft = "" }
    }

    /// The project the chat reads: the one picked, else the project of the card or deliverable on screen.
    private var chatProject: String? {
        if let project { return project }
        switch screen {
        case .board, .backlog, .discarded: return task(openTask)?.project
        case .decisions: return currentDecision?.card?.project
        case .deliverables: return book.deliverables.first { $0.id == pickedDeliverable }?.project
        case .overview: return nil
        }
    }

    /// `findClaude`, then `chatClaude` off the main actor. A ready `claude` is remembered; a problem is checked again next time.
    private func chatClaudeReady() async -> ChatClaude {
        if let chatClaudeURL { return .ready(chatClaudeURL) }
        let found = await Task.detached { chatClaude(at: findClaude(), run: ProcessRunner(), in: FileManager.default.temporaryDirectory) }.value
        if case .ready(let url) = found { chatClaudeURL = url }
        return found
    }

    /// Cards, their text and comments, clones, their history and the vault, for one project, through `chatMaterial`.
    private func gatherChatMaterial(project: String, selected: String?, claude: URL) async -> ChatMaterial {
        let tasks = snapshot.tasks
        let own = tasks.filter { $0.project == project }
        let descs = Dictionary(own.map { ($0.id, trelloCard($0.id)?.desc ?? "") }, uniquingKeysWith: { a, _ in a })
        let comments = await chatComments(own, selected: selected)
        let projectRepos = Set(own.compactMap(\.repo)).union(addedRepoNames(project))
        let folders = (helper?.repos ?? [:]).compactMapValues { $0.folder.map { URL(fileURLWithPath: $0, isDirectory: true) } }
        let vault = vaultStatus.first { $0.project == project }?.folder
        func material(history: [String: String]) -> ChatMaterial {
            chatMaterial(project: project, projectRepos: projectRepos, tasks: tasks, descs: descs, comments: comments, repoFolders: folders,
                         history: history, vault: vault, claude: claude, support: AppModel.support, selected: selected)
        }
        // History only for the clones `chatMaterial` keeps, so no other repo is read.
        let clones = material(history: [:]).repoFolders
        let history = await Task.detached { chatHistory(clones) }.value
        return material(history: history)
    }

    /// Comments as `loadDetails` reads them, for the cards still in play and the selected one.
    /// A card whose comments can't be read keeps what the app already has.
    private func chatComments(_ cards: [TaskItem], selected: String?) async -> [String: [TrelloComment]] {
        var found: [String: [TrelloComment]] = [:]
        for card in cards { found[card.id] = details[card.id]?.comments ?? comments[card.id] }
        guard let reader = try? await trelloAccess().reader else { return found.compactMapValues { $0 } }
        let wanted = cards.filter { ![.done, .discarded].contains($0.list) || $0.id == selected }.map(\.id)
        for id in wanted {
            let r = await Web.load(reader.comments(card: id))
            if r.status == 200, let read = try? decodeComments(r.data) { found[id] = read }
        }
        return found.compactMapValues { $0 }
    }

    // MARK: Applying

    /// Applies one proposal as the user. The card is compared with what was checked first; in `--sample` nothing is sent.
    func applyChat(_ id: String) {
        guard let item = chat.proposal(id: id) else { return }
        guard let write = chat.apply(id, current: chatCardSnapshot(chatTask(item.proposal.card))) else { return }
        if sample {
            chat.finished(id, ok: false, message: "Sample board: nothing was changed")
            say("Sample board: nothing was changed")
            return
        }
        switch chatDispatch(write, lists: lists) {
        case .refused(let why):
            chat.finished(id, ok: false, message: why)
        case .outbox(let card, let text):
            guard let decision = snapshot.decisions.first(where: { $0.card?.id == card || $0.card?.shortLink == card }), let cardID = decision.card?.id else {
                chatAnswerSettled(card: card, event: .notQueued("This card has no open decision any more."))
                return
            }
            if let reason = answer(text, typed: false, to: decision) {
                chatAnswerSettled(card: card, event: .notQueued(reason))
            } else {
                chatAnswerSettled(card: cardID, event: .queued)
            }
        case .request(let request):
            guard onCherry else {
                chat.finished(id, ok: false, message: "Cards change from the chat only on Cherry Flow's own board.")
                return
            }
            Task {
                let r = await Web.load(request)
                let ok = r.status == 200
                chat.finished(id, ok: ok, message: ok ? "" : agentError(r))
                say(ok ? "Changed as you asked" : "Not changed. \(agentError(r))")
                hurryTrello()
            }
        }
    }

    /// What a decision answer from the chat became: only `ChatSession.settle`, whose lookup is tested in CherryCore.
    func chatAnswerSettled(card: String, event: ChatAnswerEvent) {
        if chat.working { chatSettlesWhileAsking.append((card, event)) }
        chat.settle(card: card, event: event)
    }

    // MARK: New chat and launch

    /// Starts over: drops the conversation, its session and its proposals. A turn still running is dropped too.
    func newChat() {
        chatEpoch += 1
        chatSettlesWhileAsking = []
        chat.newChat()
        chatDraft = ""
    }

    /// Proposals left by the last run of the app can't be applied any more.
    func clearChatAtLaunch() {
        do { try ChatProposalStore(support: AppModel.support).clear() }
        catch { chat.problem = "Could not clear stored proposals: \(error.localizedDescription)" }
    }

    // MARK: Helpers

    /// The board's task for a card id or short link.
    private func chatTask(_ card: String?) -> TaskItem? {
        guard let card else { return nil }
        return snapshot.tasks.first { $0.id == card || $0.shortLink == card }
    }

    /// The card as it is now, through `cardSnapshot`.
    private func chatCardSnapshot(_ task: TaskItem?) -> CardSnapshot? {
        cardSnapshot(task: task, desc: task.flatMap { trelloCard($0.id)?.desc } ?? "", decision: task.flatMap { t in snapshot.decisions.first { $0.card?.id == t.id } })
    }
}

/// `git log` (`chatHistoryArguments`) in each clone, by repo. A clone where it fails is left out.
private func chatHistory(_ clones: [String: URL]) -> [String: String] {
    let runner = ProcessRunner()
    var history: [String: String] = [:]
    for (repo, folder) in clones {
        let r = runner.run(chatHistoryArguments(), in: folder)
        if r.status == 0 { history[repo] = r.out }
    }
    return history
}
