import Foundation
import CherryCore

// Step 12 (CF-242): the chat, kept in the shared model so it survives screen changes until New chat.
// Every decision is a tested CherryCore function (ChatAppGlue): which screen and id the agent is told (`chatContext`),
// what it reads (`chatMaterial`, `chatProjectRepos`), what a card looked like at Apply (`cardSnapshot`), how a write
// leaves (`chatDispatch`) and how a decision answer settles (`ChatSession.settle`). This file gathers inputs and sends writes.
// The only processes it starts: `claude` through `ChatSession.ask` (whose runner, `ChatReadyRunner`, checks that same
// executable with `claudeReady` before each launch) and `git log` (`chatHistoryArguments`) in each repo clone.

extension AppModel {
    // MARK: Asking

    /// Sends the question with the screen on view. In `--sample` it answers with a canned reply and starts nothing.
    func askChat(_ question: String) async {
        let text = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !chat.working else { return }
        let shown = chatShown
        if sample {
            await askSampleChat(text, shown: shown)
            return
        }
        guard let project = shown.project else {
            chat.problem = "Pick a project first, so the agent reads only that project."
            return
        }
        // One Claude session reads one project: another project starts a new conversation.
        if let asked = chatProjectAsked, asked != project {
            newChat()
            say("New chat for \(project). A chat reads one project at a time.")
        }
        guard let claude = findClaude() else {
            chat.problem = "Claude Code was not found. Install it, then ask again."
            return
        }
        let context = chatContext(screen: shown.screen, project: project, openTask: shown.card, pickedDecision: shown.decision, pickedDeliverable: shown.deliverable)
        let epoch = chatEpoch
        chat.problem = nil
        chat.working = true

        let inputs = chatInputs(project: project, selected: context.card ?? context.decisionCard, claude: URL(fileURLWithPath: claude))
        let reader = try? await trelloAccess().reader
        let material = await Task.detached { await assembleChatMaterial(inputs, reader: reader) }.value
        guard epoch == chatEpoch else { return }

        // `ask` runs on a copy, because an @Observable property can't stay borrowed across the await.
        let before = chat.turns.count
        var session = chat
        await session.ask(text, context: context, material: material, decisions: snapshot.decisions, run: ChatReadyRunner(ProcessRunner()))
        guard epoch == chatEpoch else {
            // That conversation is gone. Its save may have written over the new one's proposals: put the live ones back.
            if let store = chat.store { try? store.save(chat.turns.flatMap(\.proposals)) } else { clearChatAtLaunch() }
            return
        }
        // Proposals applied or settled while the turn ran keep their live state, not the copy's.
        let live = Dictionary(chat.turns.flatMap(\.proposals).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var changed = false
        for t in session.turns.indices.prefix(before) {
            for i in session.turns[t].proposals.indices {
                if let now = live[session.turns[t].proposals[i].id], now != session.turns[t].proposals[i] {
                    session.turns[t].proposals[i] = now
                    changed = true
                }
            }
        }
        if changed, let store = session.store {
            do { try store.save(session.turns.flatMap(\.proposals)) }
            catch { session.problem = "Could not save chat proposals: \(error.localizedDescription)" }
        }
        chat = session
        if chat.id != nil { chatProjectAsked = project }
        if chat.problem == nil { chatDraft = "" }
    }

    /// The canned reply of `--sample`: no runner, no files. It edits the card on screen, else the first sample card.
    private func askSampleChat(_ text: String, shown: ChatShown) async {
        let target = chatTask(shown.card ?? shown.decision) ?? snapshot.tasks.first { $0.project == shown.project } ?? snapshot.tasks.first
        let project = shown.project ?? target?.project
        let context = chatContext(screen: shown.screen, project: project, openTask: shown.card, pickedDecision: shown.decision, pickedDeliverable: shown.deliverable)
        let epoch = chatEpoch
        chat.problem = nil
        chat.working = true
        try? await Task.sleep(for: .seconds(1))
        guard epoch == chatEpoch else { return }
        chat.turns.append(SampleChat.turn(question: text, context: context, snapshot: chatCardSnapshot(target)))
        chat.working = false
        chatDraft = ""
    }

    /// What the screen shows now, resolved as the screens resolve it: the deliverable or decision on view, not the raw selection.
    struct ChatShown {
        var screen: ChatAppScreen
        var project: String?
        var card: String?, decision: String?, deliverable: String?
    }

    var chatShown: ChatShown {
        let screen = ChatAppScreen(rawValue: self.screen.rawValue) ?? .overview
        var shown = ChatShown(screen: screen, project: project)
        switch screen {
        case .board, .backlog, .discarded:
            shown.card = task(openTask)?.id
            shown.project = project ?? task(openTask)?.project
        case .decisions:
            // A group's reply or the no-checks list is shown instead of one decision (as `DecisionsView` decides).
            let group = decisionGroups.contains { $0.id == pickedGroup }
            let apart = pickedGroup == AppModel.noChecks && !withoutChecks(decisions).isEmpty
            let current = group || apart ? nil : currentDecision?.card
            shown.decision = current?.id
            shown.project = project ?? current?.project
        case .deliverables:
            let current = deliverables.first { $0.id == pickedDeliverable } ?? deliverables.first
            shown.deliverable = current?.id
            shown.project = project ?? current?.project
        case .overview:
            break
        }
        return shown
    }

    /// Everything `chatMaterial` needs, read on the main actor so the rest can run off it.
    private func chatInputs(project: String, selected: String?, claude: URL) -> ChatInputs {
        let tasks = snapshot.tasks
        let own = tasks.filter { $0.project == project }
        let othersAdded = step9ByProject.keys.filter { !sameName($0, project) }.reduce(into: Set<String>()) { $0.formUnion(addedRepoNames($1)) }
        return ChatInputs(
            project: project,
            projectRepos: chatProjectRepos(project: project, tasks: tasks, served: repos ?? [], added: addedRepoNames(project), addedByOthers: othersAdded),
            tasks: tasks,
            descs: Dictionary(own.map { ($0.id, trelloCard($0.id)?.desc ?? "") }, uniquingKeysWith: { a, _ in a }),
            known: Dictionary(own.compactMap { t in (details[t.id]?.comments ?? comments[t.id]).map { (t.id, $0) } }, uniquingKeysWith: { a, _ in a }),
            reread: own.filter { ![.done, .discarded].contains($0.list) || $0.id == selected }.map(\.id),
            folders: (helper?.repos ?? [:]).compactMapValues { $0.folder.map { URL(fileURLWithPath: $0, isDirectory: true) } },
            vault: vaultStatus.first { $0.project == project }?.folder,
            claude: claude,
            support: AppModel.support,
            selected: selected
        )
    }

    // MARK: Applying

    /// Applies one proposal as the user. The card is compared with what was checked first; in `--sample` nothing is sent.
    func applyChat(_ id: String) {
        guard let item = chat.proposal(id: id) else { return }
        let target = chatTask(item.proposal.card)
        // The board read before a chat write can't show that write: wait for a read that came after it.
        if let target, let wrote = chatCardWrites[target.id], (trello.lastGood ?? .distantPast) <= wrote {
            say("\(target.title) was just changed. Apply again once the board has been read.")
            return
        }
        guard let write = chat.apply(id, current: chatCardSnapshot(target)) else { return }
        if sample {
            chat.finished(id, ok: false, message: "Sample board: nothing was changed")
            say("Sample board: nothing was changed")
            return
        }
        switch chatDispatch(write, lists: lists) {
        case .refused(let why):
            chat.finished(id, ok: false, message: why)
        case .outbox(let card, let text):
            // A refusal belongs to this proposal only; the outbox's events settle the one whose answer it holds.
            guard let decision = snapshot.decisions.first(where: { $0.card?.id == card || $0.card?.shortLink == card }), let cardID = decision.card?.id else {
                chat.finished(id, ok: false, message: "This card has no open decision any more.")
                return
            }
            if let reason = answer(text, typed: false, to: decision) {
                chat.finished(id, ok: false, message: reason)
            } else {
                chatAnswerSettled(card: cardID, event: .queued)
            }
        case .request(let request):
            guard onCherry else {
                chat.finished(id, ok: false, message: "Cards change from the chat only on Cherry Flow's own board.")
                return
            }
            let epoch = chatEpoch, card = target?.id
            if let card { chatCardWrites[card] = .distantFuture }
            Task {
                let r = await Web.load(request)
                if let card { chatCardWrites[card] = Date() }
                let ok = r.status == 200
                say(ok ? "Changed as you asked" : "Not changed. \(agentError(r))")
                hurryTrello()
                guard epoch == chatEpoch else { return } // another conversation may use this proposal id now
                chat.finished(id, ok: ok, message: ok ? "" : agentError(r))
            }
        }
    }

    /// What a decision answer from the chat became: only `ChatSession.settle`, whose lookup is tested in CherryCore.
    func chatAnswerSettled(card: String, event: ChatAnswerEvent) {
        chat.settle(card: card, event: event)
    }

    // MARK: New chat and launch

    /// Starts over: drops the conversation, its session and its proposals. A turn or write still running is dropped too.
    func newChat() {
        chatEpoch += 1
        chatProjectAsked = nil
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

/// The model's inputs for one turn's material, copied on the main actor.
struct ChatInputs: Sendable {
    var project: String
    var projectRepos: Set<String>
    var tasks: [TaskItem]
    var descs: [String: String]
    var known: [String: [TrelloComment]] // comments the app already has, kept when a read fails
    var reread: [String] // cards whose comments are read again, as `loadDetails` reads them
    var folders: [String: URL]
    var vault: URL?
    var claude: URL
    var support: URL
    var selected: String?
}

/// Reads comments, runs `git log` in the clones `chatMaterial` keeps and builds the material, off the main actor.
private func assembleChatMaterial(_ i: ChatInputs, reader: TrelloReader?) async -> ChatMaterial {
    var comments = i.known
    if let reader {
        for id in i.reread {
            let r = await Web.load(reader.comments(card: id))
            if r.status == 200, let read = try? decodeComments(r.data) { comments[id] = read }
        }
    }
    func material(history: [String: String]) -> ChatMaterial {
        chatMaterial(project: i.project, projectRepos: i.projectRepos, tasks: i.tasks, descs: i.descs, comments: comments, repoFolders: i.folders,
                     history: history, vault: i.vault, claude: i.claude, support: i.support, selected: i.selected)
    }
    // History only for the clones `chatMaterial` keeps, so no other repo is read.
    let runner = ProcessRunner()
    var history: [String: String] = [:]
    for (repo, folder) in material(history: [:]).repoFolders {
        let r = runner.run(chatHistoryArguments(), in: folder)
        if r.status == 0 { history[repo] = r.out }
    }
    return material(history: history)
}
