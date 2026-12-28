import Foundation
import CherryCore

// Step 12 (CF-242): the chat, kept in the shared model so it survives screen changes until New chat.
// Every decision is a tested CherryCore function (ChatAppGlue): which screen and id the agent is told (`chatContext`),
// what it reads (`chatMaterial`, `chatRepoContext`), what a card looked like at Apply (`cardSnapshot`), how a write
// leaves (`chatDispatch`) and how a decision answer settles (`ChatSession.settle`). This file gathers inputs and sends writes.
// ChatSession checks Claude before each launch and can use the restricted Codex backup.

extension AppModel {
    // MARK: Asking

    // MARK: Attachments

    /// Validates and stages files picked or dropped in the chat composer without blocking the conversation on refusals.
    func attachChatFiles(_ urls: [URL]) {
        guard !urls.isEmpty, !chat.working else { return }
        let staged = stageChatAttachments(urls: urls, existing: chatAttachments)
        chatAttachments = staged.attachments
        chatAttachmentProblem = staged.problem
    }

    /// Removes one staged attachment before sending.
    func removeChatAttachment(_ id: String) {
        chatAttachments.removeAll { $0.id == id }
        chatAttachmentProblem = nil
    }

    /// Dismisses the composer's attachment error banner.
    func clearChatAttachmentProblem() {
        chatAttachmentProblem = nil
    }

    /// Sends the question with the screen on view and any staged files. In `--sample` it answers with a canned reply and starts nothing.
    func askChat(_ question: String) async {
        let text = question.trimmingCharacters(in: .whitespacesAndNewlines)
        let pendingAttachments = chatAttachments
        guard (!text.isEmpty || !pendingAttachments.isEmpty), !chat.working else { return }
        let shown = chatShown
        if sample {
            await askSampleChat(text, attachments: pendingAttachments, shown: shown)
            return
        }
        guard let project = shown.project else {
            chat.problem = String(localized: "Pick a project first, so the agent reads only that project.", table: "AppMessages", bundle: .cherry)
            return
        }
        changeChatProject(to: project)
        guard let claude = chat.usingBackup ? "claude" : findClaude() else {
            chat.problem = String(localized: "Claude Code was not found. Install it, then ask again.", table: "AppMessages", bundle: .cherry)
            if !pendingAttachments.isEmpty { chatAttachments = pendingAttachments }
            return
        }
        let context = chatContext(screen: shown.screen, project: project, openTask: shown.card, pickedDecision: shown.decision, pickedDeliverable: shown.deliverable)
        let epoch = chatEpoch
        chatProjectAsked = project
        // The question shows at once as a pending turn and the field empties (CF-272); `ask` answers that same turn.
        let before = chat.turns.count
        chat.begin(text, context: context, attachments: pendingAttachments)
        chatDraft = ""
        chatAttachments = []
        chatAttachmentProblem = nil

        let dispatcher = folder
        let clonePaths = await prepareChatClones(project: project)
        guard epoch == chatEpoch else { return }
        chat.clonePaths = clonePaths
        let inputs = chatInputs(project: project, selected: context.card ?? context.decisionCard,
                                claude: URL(fileURLWithPath: claude), clonePaths: clonePaths)
        let reader = try? await trelloAccess().reader
        var material = await Task.detached { await assembleChatMaterial(inputs, reader: reader) }.value
        guard epoch == chatEpoch else { return }
        material.projectRules = projectRulesText(project)
        await addChatBuilderModels(to: &material, dispatcher: dispatcher)
        guard epoch == chatEpoch, dispatcher == folder else { return }

        // `ask` runs on a copy, because an @Observable property can't stay borrowed across the await.
        var session = chat
        let backup = chatBackup(for: project)
        let outcome = await session.ask(
            text,
            context: context,
            material: material,
            decisions: snapshot.decisions,
            attachments: pendingAttachments,
            language: .app, // the reply follows the app's language (CF-420)
            backup: backup,
            run: ChatReadyRunner(ProcessRunner())
        )
        guard epoch == chatEpoch else {
            if let sid = session.id {
                try? ChatSession.removeSessionFolderIfSafe(support: material.support, session: sid)
            }
            return
        } // New chat revoked its owner, so it wrote nothing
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
            catch { session.problem = String(localized: "Could not save chat proposals: \(error.localizedDescription)", table: "AppMessages", bundle: .cherry) }
        }
        chat = session
        chatDraft = CherryCore.chatDraft(after: outcome, current: chatDraft)
        if case .failed = outcome, !pendingAttachments.isEmpty {
            let currentIDs = Set(chatAttachments.map(\.id))
            let restored = pendingAttachments.filter { !currentIDs.contains($0.id) }
            chatAttachments = restored + chatAttachments
        }
    }

    private func chatBackup(for project: String) -> ChatBackup? {
        guard let codex = ChatBackup.findCodex(),
              let reader = Bundle.main.executableURL else { return nil }
        let chain = modelChain(.question, settings: appSettings, project: step9(project), repo: nil)
        return ChatBackup(chain: chain, executable: codex, materialReader: reader.path, run: ProcessRunner().run(_:in:input:))
    }

    /// The canned reply of `--sample`: no runner, no files. It edits the card on screen, else the first sample card.
    private func askSampleChat(_ text: String, attachments: [ChatAttachment], shown: ChatShown) async {
        let target = chatTask(shown.card ?? shown.decision) ?? snapshot.tasks.first { $0.project == shown.project } ?? snapshot.tasks.first
        let project = shown.project ?? target?.project
        let context = chatContext(screen: shown.screen, project: project, openTask: shown.card, pickedDecision: shown.decision, pickedDeliverable: shown.deliverable)
        let epoch = chatEpoch
        chat.begin(text, context: context, attachments: attachments)
        chatDraft = ""
        chatAttachments = []
        chatAttachmentProblem = nil
        try? await Task.sleep(for: .seconds(1))
        guard epoch == chatEpoch else { return }
        chat.finish(SampleChat.turn(question: text, context: context, attachments: attachments, snapshot: chatCardSnapshot(target)))
        chat.working = false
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

    /// The model's values `chatMaterial` needs, copied on the main actor without looking at any card; the per-card work is
    /// done by `assembleChatMaterial` off it. Only the projects' added repos are read here (a few projects, not cards).
    private func chatInputs(project: String, selected: String?, claude: URL, clonePaths: [SessionClone]) -> ChatInputs {
        let othersAdded = step9ByProject.keys.filter { !sameName($0, project) }.reduce(into: Set<String>()) { $0.formUnion(addedRepoNames($1)) }
        return ChatInputs(
            project: project, tasks: snapshot.tasks, lists: trello.value ?? [],
            details: details.mapValues(\.comments), cached: comments,
            served: repos ?? [], businesses: repoBusinesses, configBusinesses: configBusinesses, added: addedRepoNames(project), addedByOthers: othersAdded,
            keptBusiness: step9(project).business, configuredRepos: Set(sessionCloneRepos(step: step9(project))), clonePaths: clonePaths,
            vaults: vaultStatus, claude: claude, support: AppModel.support, selected: selected
        )
    }

    // MARK: Applying

    /// Applies one proposal as the user. The card is read again from the board first and compared with what was checked;
    /// the card stays busy from that read until its write ends, and the write goes to the board that read came from.
    /// In `--sample` nothing is read or sent.
    func applyChat(_ id: String, confirmedModelChange: Bool = false) {
        guard let item = chat.proposal(id: id), item.state == .ready, !chatApplying.contains(id) else { return }
        guard item.proposal.kind != .changeModel || confirmedModelChange else { return }
        let target = chatTask(item.proposal.card)
        if sample {
            guard chat.apply(id, current: chatCardSnapshot(target)) != nil else { return }
            chat.finished(id, ok: false, message: String(localized: "Sample board: nothing was changed", table: "AppMessages", bundle: .cherry))
            say(String(localized: "Sample board: nothing was changed", table: "AppMessages", bundle: .cherry))
            return
        }
        if let target, chatBusyCards.contains(target.id) || busyCards.contains(target.id) {
            say(String(localized: "\(target.title) is being changed. Apply again in a moment.", table: "AppMessages", bundle: .cherry))
            return
        }
        let epoch = chatEpoch, board = store, from = folder
        chatApplying.insert(id)
        if let target { chatBusyCards.insert(target.id) }
        Task {
            defer {
                if epoch == chatEpoch { chatApplying.remove(id) }
                if let target { chatBusyCards.remove(target.id) }
            }
            var current: CardSnapshot?
            var modelChoices: Set<String> = []
            var activity: Date?
            if let target {
                guard case .read(let now, let readActivity) = await chatFreshCard(target, on: board) else {
                    say(String(localized: "The board could not be read, so nothing was changed. Try again.", table: "AppMessages", bundle: .cherry))
                    return
                }
                current = now
                activity = readActivity
            }
            if item.proposal.kind == .changeModel, let currentCard = current?.card {
                current?.builderModel = await readChatBuilderModel(card: currentCard, dispatcher: from)
                await readModelIDs()
                modelChoices = chatModelChoices(known: modelIDs)
            }
            // The proposal belongs to the conversation and board it was checked on.
            guard epoch == chatEpoch, board == store, from == folder else { return }
            guard let write = chat.apply(id, current: current, modelChoices: modelChoices, confirmedModelChange: confirmedModelChange) else { return }
            await sendChatWrite(write, id: id, activity: activity, board: board, epoch: epoch)
        }
    }

    /// Sends a checked write to CherryAgent, the dispatcher, or the decision outbox.
    private func sendChatWrite(_ write: ChatWrite, id: String, activity: Date?, board: CardStore, epoch: Int) async {
        switch chatDispatch(write, lists: lists) {
        case .start(let card):
            let result = await requestReadyTaskStart(card: card, activity: activity)
            guard epoch == chatEpoch else { return }
            chat.finished(id, ok: result == .started, message: startTaskMessage(result))
        case .changeModel(let card, let before, let model):
            await applyChatBuilderModel(card: card, before: before, model: model, proposal: id, board: board, epoch: epoch)
        case .refused(let why):
            chat.finished(id, ok: false, message: why)
        case .outbox(let card, let text):
            // A refusal belongs to this proposal only; the outbox's events settle the one whose answer it holds.
            guard let decision = snapshot.decisions.first(where: { $0.card?.id == card || $0.card?.shortLink == card }), let cardID = decision.card?.id else {
                chat.finished(id, ok: false, message: String(localized: "This card has no open decision any more.", table: "AppMessages", bundle: .cherry))
                return
            }
            if let reason = answer(text, typed: false, to: decision) {
                chat.finished(id, ok: false, message: reason)
            } else {
                chatAnswerSettled(card: cardID, event: .queued)
            }
        case .request(let request):
            guard case .cherry = board else {
                chat.finished(id, ok: false, message: String(localized: "Cards change from the chat only on Cherry Flow's own board.", table: "AppMessages", bundle: .cherry))
                return
            }
            let r = await Web.load(request, store: board)
            let ok = r.status == 200
            say(ok ? String(localized: "Changed as you asked", table: "AppMessages", bundle: .cherry) : String(localized: "Not changed. \(agentError(r))", table: "AppMessages", bundle: .cherry))
            hurryTrello()
            guard epoch == chatEpoch else { return } // another conversation may use this proposal id now
            chat.finished(id, ok: ok, message: ok ? "" : agentError(r))
        }
    }

    /// What a fresh board read found: the card now (nil when it is not on the board any more), or nothing readable.
    private enum ChatFreshCard { case read(CardSnapshot?, Date?), unreadable }

    /// The card as the board has it now, read from `board`.
    private func chatFreshCard(_ task: TaskItem, on board: CardStore) async -> ChatFreshCard {
        guard let reader = try? await trelloAccess().reader else { return .unreadable }
        let r = await Web.load(reader.board(), store: board)
        guard r.status == 200, let read = try? decodeLists(r.data) else { return .unreadable }
        for list in read {
            guard let found = list.cards.first(where: { $0.id == task.id }), let kind = ListKind(listName: list.name) else { continue }
            var now = task
            now.name = found.name
            now.list = kind
            return .read(cardSnapshot(task: now, desc: found.desc, decision: snapshot.decisions.first { $0.card?.id == task.id }), found.lastActivity)
        }
        return .read(nil, nil)
    }

    /// What a decision answer from the chat became: only `ChatSession.settle`, whose lookup is tested in CherryCore.
    func chatAnswerSettled(card: String, event: ChatAnswerEvent) {
        chat.settle(card: card, event: event)
    }

    // MARK: Operator Split (CF-643)

    /// Opens the Chat on this decision's project with the proposal in the composer. Nothing is sent and the card is not touched.
    func openChat(project: String, draft: String, for decision: Decision) {
        // The Chat reads the project of the decision on screen, so it is this one.
        if let card = decision.card?.id { screen = .decisions; pickedDecision = card }
        let project = project.isEmpty ? decision.card?.project ?? "" : project
        if prefillChat(self, project: project, draft: draft) {
            say(String(localized: "New chat for \(project). A chat reads one project at a time.", table: "AppMessages", bundle: .cherry))
        }
    }

    // MARK: New chat and launch

    private func changeChatProject(to project: String) {
        guard let asked = chatProjectAsked, asked != project else { return }
        newChat(changingTo: project)
        say(String(localized: "New chat for \(project). A chat reads one project at a time.", table: "AppMessages", bundle: .cherry))
    }

    /// Starts over: drops the conversation, its session and its proposals. A turn or write still running is dropped too.
    func newChat(changingTo project: String? = nil) {
        resetChatClones(changingTo: project)
        chatEpoch += 1
        chat.owner?.revoke() // a turn of this conversation still running can no longer write proposals.json
        chat.owner = ChatOwner()
        // A first turn may have saved on its copy before `askChat` published it: give New chat the folder so it clears that file.
        if !sample, chat.store == nil { chat.store = ChatProposalStore(support: AppModel.support, owner: chat.owner) }
        chatProjectAsked = project
        chatApplying.removeAll()
        chat.newChat()
        chatDraft = ""
        chatAttachments = []
        chatAttachmentProblem = nil
    }

    /// Proposals left by the last run of the app can't be applied any more.
    func clearChatAtLaunch() {
        do { try ChatProposalStore(support: AppModel.support).clear() }
        catch { chat.problem = String(localized: "Could not clear stored proposals: \(error.localizedDescription)", table: "AppMessages", bundle: .cherry) }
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

/// The model's values for one turn's material, copied on the main actor.
struct ChatInputs: Sendable {
    var project: String
    var tasks: [TaskItem]
    var lists: [TrelloList] // the board read, for each card's text
    var details: [String: [TrelloComment]] // comments of cards opened in the app
    var cached: [String: [TrelloComment]] // comments read with the questions
    var served: Set<String>
    var businesses: [String: String]
    var configBusinesses: Set<String> // config.json's businesses (`wip`)
    var added: Set<String>
    var addedByOthers: Set<String>
    var keptBusiness: String?
    var configuredRepos: Set<String>
    var clonePaths: [SessionClone]
    var vaults: [VaultProjectStatus]
    var claude: URL
    var support: URL
    var selected: String?
}

/// Off the main actor: picks the project's cards and their text, reads comments as `loadDetails` does, runs `git log`
/// in the clones `chatMaterial` keeps, and builds the material.
private func assembleChatMaterial(_ i: ChatInputs, reader: TrelloReader?) async -> ChatMaterial {
    let own = i.tasks.filter { $0.project == i.project }
    let cardsByID = Dictionary(i.lists.flatMap(\.cards).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
    let descs = Dictionary(own.map { ($0.id, cardsByID[$0.id]?.desc ?? "") }, uniquingKeysWith: { a, _ in a })
    var comments = Dictionary(own.compactMap { t in (i.details[t.id] ?? i.cached[t.id]).map { (t.id, $0) } }, uniquingKeysWith: { a, _ in a })
    if let reader {
        // Comments are read again for the cards still in play and the selected one; a failed read keeps what the app had.
        for t in own where ![.done, .discarded].contains(t.list) || t.id == i.selected {
            let r = await Web.load(reader.comments(card: t.id))
            if r.status == 200, let read = try? decodeComments(r.data) { comments[t.id] = read }
        }
    }
    let repos = chatRepoContext(project: i.project, tasks: i.tasks, served: i.served, added: i.added, addedByOthers: i.addedByOthers,
                                businesses: i.businesses, configBusinesses: i.configBusinesses, keptBusiness: i.keptBusiness)
    let folders = Dictionary(i.clonePaths.map { ($0.repo, $0.path) }, uniquingKeysWith: { first, _ in first })
    let vault = i.vaults.first { $0.project == i.project }?.folder
    func material(history: [String: String]) -> ChatMaterial {
        chatMaterial(project: i.project, projectRepos: repos.project.union(i.configuredRepos), unassignedRepos: repos.unassigned, tasks: i.tasks, descs: descs, comments: comments, repoFolders: folders,
                     history: history, vault: vault, claude: i.claude, support: i.support, selected: i.selected)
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

extension AppModel: ChatPrefilling {
    var chatProject: String? { chatProjectAsked }
}
