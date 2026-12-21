import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// Holds one in-app chat conversation until New chat: writes fresh card and history files per turn,
// keeps the conversation across screens, asks for at most one fix on a bad shape or refused proposal,
// and saves every checked proposal to disk before the caller can show an Apply button.

/// Lifecycle state of one proposal inside a chat turn.
public enum ChatProposalState: Codable, Equatable, Sendable {
    case ready
    case applying
    case applied
    /// The card changed since the proposal was checked. `fresh` is the same change re-based on the current card,
    /// or nil when there is nothing left to apply it to.
    case stale(String, fresh: CheckedProposal?)
    case refused(String)
    case failed(String)
}

/// One validated or refused proposal shown in a chat turn and persisted before display.
public struct ChatProposalItem: Codable, Equatable, Identifiable, Sendable {
    public var checked: CheckedProposal
    public var state: ChatProposalState
    /// A line shown beside the item, such as how long until a queued answer is sent.
    public var note: String?

    public var id: String { checked.id }
    public var proposal: ChatProposal { checked.proposal }

    public init(checked: CheckedProposal, state: ChatProposalState = .ready, note: String? = nil) {
        self.checked = checked
        self.state = state
        self.note = note
    }
}

private struct ChatStorageError: LocalizedError, Sendable {
    var message: String
    var errorDescription: String? { message }
}

private struct StoredProposalsEnvelope: Codable {
    var sessionTag: String?
    var proposals: [ChatProposalItem]
}

/// The conversation that may write `proposals.json`. New chat revokes it, so a turn of the old conversation
/// still running can't write the shared file afterwards. A save holds the lock, so revoking waits for one in progress.
public final class ChatOwner: Equatable, @unchecked Sendable {
    private let lock = NSLock()
    private var current = true

    public init() {}

    public static func == (a: ChatOwner, b: ChatOwner) -> Bool { a === b }

    public var isCurrent: Bool { lock.lock(); defer { lock.unlock() }; return current }

    public func revoke() { lock.lock(); current = false; lock.unlock() }

    /// Runs `body` only while this conversation is current, holding the lock. False when revoked.
    func whileCurrent(_ body: () throws -> Void) throws -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard current else { return false }
        try body()
        return true
    }
}

/// Persists all proposals for the active chat session to `<support>/chat/proposals.json`.
public struct ChatProposalStore: Equatable, Sendable {
    public var support: URL
    /// Optional conversation tag used to invalidate records left behind by an earlier session.
    public var sessionTag: String?
    /// When set, saving and clearing happen only while this conversation is current.
    public var owner: ChatOwner?

    public init(support: URL, sessionTag: String? = nil, owner: ChatOwner? = nil) {
        self.support = support
        self.sessionTag = sessionTag
        self.owner = owner
    }

    /// `<support>/chat/proposals.json`
    public var fileURL: URL {
        support
            .appendingPathComponent("chat", isDirectory: true)
            .appendingPathComponent("proposals.json", isDirectory: false)
    }

    /// Writes every proposal for the current session atomically.
    public func save(_ items: [ChatProposalItem]) throws {
        if let owner {
            guard try owner.whileCurrent({ try write(items) }) else { throw ChatStorageError(message: "This chat was replaced by a new one.") }
            return
        }
        try write(items)
    }

    private func write(_ items: [ChatProposalItem]) throws {
        let folder = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let data = try encodeEnvelope(items)
        try data.write(to: fileURL, options: .atomic)
    }

    /// Loads stored proposals, or an empty list when `proposals.json` is confirmed missing
    /// or belongs to a different session tag. Surfaces permission errors instead of masking them.
    public func load() throws -> [ChatProposalItem] {
        let data: Data
        do {
            data = try Data(contentsOf: fileURL)
        } catch {
            if isConfirmedMissing(error) {
                return []
            }
            throw error
        }
        let decoder = JSONDecoder()
        if let envelope = try? decoder.decode(StoredProposalsEnvelope.self, from: data) {
            if let expectedTag = sessionTag, envelope.sessionTag != expectedTag {
                return []
            }
            return envelope.proposals
        }
        let legacyItems = try decoder.decode([ChatProposalItem].self, from: data)
        if sessionTag != nil {
            return []
        }
        return legacyItems
    }

    /// Looks up one stored proposal by id.
    public func proposal(id: String) throws -> ChatProposalItem? {
        try load().first { $0.id == id }
    }

    /// Removes `proposals.json` when present. Treats only a confirmed missing file (`ENOENT`) as cleared;
    /// surfaces permission and other deletion errors (including a non-searchable parent directory)
    /// and attempts an in-place wipe when unlink is blocked.
    public func clear() throws {
        if let owner {
            guard try owner.whileCurrent({ try remove() }) else { throw ChatStorageError(message: "This chat was replaced by a new one.") }
            return
        }
        try remove()
    }

    private func remove() throws {
        let fm = FileManager.default
        do {
            let attrs = try fm.attributesOfItem(atPath: fileURL.path)
            if (attrs[.type] as? FileAttributeType) == .typeDirectory {
                throw ChatStorageError(message: "Expected proposals.json to be a file, not a directory.")
            }
        } catch {
            if isConfirmedMissing(error) {
                return
            }
            throw error
        }

        do {
            try fm.removeItem(at: fileURL)
        } catch {
            if isConfirmedMissing(error) {
                return
            }
            if let empty = try? encodeEnvelope([]) {
                try? empty.write(to: fileURL)
            }
            throw error
        }
    }

    private func encodeEnvelope(_ items: [ChatProposalItem]) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(StoredProposalsEnvelope(sessionTag: sessionTag, proposals: items))
    }
}

/// One question-and-answer turn in a chat session. `pending` while the agent is still answering the question.
public struct ChatTurn: Equatable, Identifiable, Sendable {
    public var id: String
    public var question: String
    public var context: ChatScreenContext
    public var attachments: [ChatAttachment]
    public var answer: String?
    public var blocks: [ExplainBlock]?
    public var proposals: [ChatProposalItem]
    public var backupProvider: String?
    public var pending: Bool
    /// Set when the turn got a reply but reported a problem (a proposal withheld for a bad shape): the turn shows as failed.
    public var problem: String?

    public init(
        id: String = UUID().uuidString,
        question: String,
        context: ChatScreenContext,
        attachments: [ChatAttachment] = [],
        answer: String? = nil,
        blocks: [ExplainBlock]? = nil,
        proposals: [ChatProposalItem] = [],
        backupProvider: String? = nil,
        pending: Bool = false,
        problem: String? = nil
    ) {
        self.id = id
        self.question = question
        self.context = context
        self.attachments = attachments
        self.answer = answer
        self.blocks = blocks
        self.proposals = proposals
        self.backupProvider = backupProvider
        self.pending = pending
        self.problem = problem
    }
}

/// How one `ask` ended: the pending turn got its answer; got an answer but the turn reported a problem (a proposal withheld
/// for a bad shape), so the turn stays and its question also goes back to the draft; or it was dropped and its question goes back.
public enum ChatTurnOutcome: Equatable, Sendable {
    case answered
    case answeredWithProblem(question: String)
    case failed(question: String)
}

/// The text field after a turn ends (CF-272): a question whose turn reported a problem comes back so it is not lost,
/// ahead of anything typed since.
public func chatDraft(after outcome: ChatTurnOutcome, current: String) -> String {
    let question: String
    switch outcome {
    case .answered: return current
    case .answeredWithProblem(let q), .failed(let q): question = q
    }
    let typed = current.trimmingCharacters(in: .whitespacesAndNewlines)
    if question.isEmpty { return typed }
    if typed.isEmpty || typed == question { return question }
    return question + " " + typed
}

/// One in-app chat conversation, kept until `newChat()`.
public struct ChatSession: Equatable, Sendable {
    public var id: String?
    public var turns: [ChatTurn]
    public var working: Bool
    public var problem: String?
    public var model: String
    public var store: ChatProposalStore?
    /// The conversation's write permission for `proposals.json`, given to every store this session makes. Nil: always.
    public var owner: ChatOwner?
    public private(set) var usingBackup = false

    private var sessionStarted: Bool
    private var sessionTag: String
    private var storeClearedForCurrentSession: Bool
    private var pendingCleanupSessionIDs: [String]

    public init(
        id: String? = nil,
        turns: [ChatTurn] = [],
        working: Bool = false,
        problem: String? = nil,
        model: String = chatDefaultModel,
        support: URL? = nil
    ) {
        self.id = id
        self.turns = turns
        self.working = working
        self.problem = problem
        self.model = model
        self.sessionStarted = (id != nil && !turns.isEmpty)
        let tag = UUID().uuidString.lowercased()
        self.sessionTag = tag
        self.pendingCleanupSessionIDs = []

        if let support {
            let activeStore = ChatProposalStore(support: support, sessionTag: tag)
            self.store = activeStore
            if turns.isEmpty {
                do {
                    try activeStore.clear()
                    self.storeClearedForCurrentSession = true
                } catch {
                    self.storeClearedForCurrentSession = false
                    if self.problem == nil {
                        self.problem = "Could not clear stored proposals: \(error.localizedDescription)"
                    }
                }
            } else {
                self.storeClearedForCurrentSession = true
            }
        } else {
            self.store = nil
            self.storeClearedForCurrentSession = false
        }
    }

    /// `<support>/chat/<session>`
    public static func sessionFolder(support: URL, session: String) -> URL {
        support
            .appendingPathComponent("chat", isDirectory: true)
            .appendingPathComponent(safeSessionSegment(session), isDirectory: true)
    }

    /// `<support>/chat/<session>/files`
    public static func filesFolder(support: URL, session: String) -> URL {
        sessionFolder(support: support, session: session)
            .appendingPathComponent("files", isDirectory: true)
    }

    /// `<support>/chat/<session>/files/attachments`
    public static func attachmentsFolder(support: URL, session: String) -> URL {
        filesFolder(support: support, session: session)
            .appendingPathComponent("attachments", isDirectory: true)
    }

    /// Removes `<support>/chat/<session>` only if both `<support>/chat` and `<session>` are real directories (never symlinks).
    public static func removeSessionFolderIfSafe(support: URL, session: String) throws {
        let chatDir = support.appendingPathComponent("chat", isDirectory: true)
        var chatStat = stat()
        guard lstat(chatDir.path, &chatStat) == 0, (chatStat.st_mode & S_IFMT) == S_IFDIR else { return }
        let folder = sessionFolder(support: support, session: session)
        var sessionStat = stat()
        if lstat(folder.path, &sessionStat) != 0 {
            // Gone already is done; any other failure (a locked parent) must stay pending for a retry.
            if errno == ENOENT { return }
            throw ChatStorageError(message: coreText("Could not remove %@.", table: "AppMessages", folder.lastPathComponent))
        }
        guard (sessionStat.st_mode & S_IFMT) == S_IFDIR else { return }
        try FileManager.default.removeItem(at: folder)
    }

    /// Sends one question with the current screen context, reusing the session id after turn 1,
    /// running at most one fix request on a bad shape or refused proposal, and saving all proposals
    /// to `<support>/chat/proposals.json` before returning.
    /// The question shows at once as a pending turn and is answered in place, so it never shows twice. On failure the pending
    /// turn is dropped and the outcome carries its question back for the draft.
    @discardableResult
    public mutating func ask(
        _ question: String,
        context: ChatScreenContext,
        material: ChatMaterial,
        decisions: [Decision] = [],
        attachments: [ChatAttachment] = [],
        maxFileBytes: Int64 = ChatAttachmentLimits.maxFileBytes,
        maxFilesPerMessage: Int = ChatAttachmentLimits.maxFilesPerMessage,
        language: OutputLanguage = .en,
        backup: ChatBackup? = nil,
        run: any CommandRunner
    ) async -> ChatTurnOutcome {
        // The pending bubble must be the question asked: one that does not match is replaced, so no answer lands on another question.
        if pendingTurn?.question != question || pendingTurn?.context != context || pendingTurn?.attachments != attachments {
            begin(question, context: context, attachments: attachments)
        }
        working = true
        problem = nil
        defer { working = false }
        guard let reply = await answer(
            question,
            context: context,
            material: material,
            decisions: decisions,
            attachments: attachments,
            maxFileBytes: maxFileBytes,
            maxFilesPerMessage: maxFilesPerMessage,
            language: language,
            backup: backup,
            run: run
        ) else {
            return .failed(question: dropPending() ?? question)
        }
        finish(reply)
        return problem == nil ? .answered : .answeredWithProblem(question: question)
    }

    /// The turn still waiting for its answer, if any.
    public var pendingTurn: ChatTurn? { turns.last { $0.pending } }

    /// Shows the question as a pending turn before the agent is asked. Returns the turn's id.
    @discardableResult
    public mutating func begin(
        _ question: String,
        context: ChatScreenContext,
        attachments: [ChatAttachment] = []
    ) -> String {
        _ = dropPending()
        let turn = ChatTurn(question: question, context: context, attachments: attachments, pending: true)
        turns.append(turn)
        working = true
        problem = nil
        return turn.id
    }

    /// Gives the pending turn its answer, blocks and proposals (it keeps its id, question and context). With no pending turn it adds `reply`.
    public mutating func finish(_ reply: ChatTurn) {
        guard let index = turns.lastIndex(where: { $0.pending }) else {
            var turn = reply
            turn.pending = false
            turns.append(turn)
            return
        }
        if !reply.attachments.isEmpty {
            turns[index].attachments = reply.attachments
        }
        turns[index].answer = reply.answer
        turns[index].blocks = reply.blocks
        turns[index].proposals = reply.proposals
        turns[index].backupProvider = reply.backupProvider
        turns[index].problem = reply.problem
        turns[index].pending = false
    }

    /// Removes the pending turn and returns its question, so the caller can put it back in the draft.
    public mutating func dropPending() -> String? {
        guard let index = turns.lastIndex(where: { $0.pending }) else { return nil }
        return turns.remove(at: index).question
    }

    /// Runs the agent for one question and saves proposals. Nil when the turn failed (`problem` says why).
    private mutating func answer(
        _ question: String,
        context: ChatScreenContext,
        material: ChatMaterial,
        decisions: [Decision],
        attachments: [ChatAttachment],
        maxFileBytes: Int64,
        maxFilesPerMessage: Int,
        language: OutputLanguage,
        backup: ChatBackup?,
        run: any CommandRunner
    ) async -> ChatTurn? {
        let supportChanged = store?.support.standardizedFileURL != material.support.standardizedFileURL
        let activeStore = ChatProposalStore(support: material.support, sessionTag: sessionTag, owner: owner)
        store = activeStore
        if supportChanged {
            storeClearedForCurrentSession = false
        }

        // Discard any leftover proposals from an earlier session before starting a fresh conversation.
        if !sessionStarted && turns.allSatisfy(\.pending) && !storeClearedForCurrentSession {
            do {
                try activeStore.clear()
                storeClearedForCurrentSession = true
            } catch {
                problem = "Could not clear stored proposals: \(error.localizedDescription)"
                return nil
            }
        }

        if owner?.isCurrent == false {
            problem = "This chat was replaced by a new one."
            return nil
        }

        if !attachments.isEmpty {
            if case .failure(let error) = validateChatAttachments(
                attachments,
                maxFileBytes: maxFileBytes,
                maxFilesPerMessage: maxFilesPerMessage
            ) {
                problem = error.message
                return nil
            }
        }

        let isResume = sessionStarted && (id != nil)
        let activeSessionID = id ?? UUID().uuidString.lowercased()
        let sessionDir = Self.sessionFolder(support: material.support, session: activeSessionID)
        let filesDir = Self.filesFolder(support: material.support, session: activeSessionID)
        let attachmentsDir = Self.attachmentsFolder(support: material.support, session: activeSessionID)

        var copiedAttachments: [ChatAttachment] = []
        var turnCommitted = false
        var validatedSessionDir = false
        var createdSessionFolder = false
        var createdAttachmentsFolder = false
        defer {
            if !turnCommitted {
                let revoked = (owner?.isCurrent == false)
                if !copiedAttachments.isEmpty || createdAttachmentsFolder {
                    cleanupDiscardedTurnAttachments(
                        copied: copiedAttachments,
                        removeEmptyAttachmentsDir: createdAttachmentsFolder,
                        support: material.support,
                        session: activeSessionID
                    )
                }
                if validatedSessionDir && ((revoked && !isResume) || (createdSessionFolder && !isResume && !sessionStarted)) {
                    try? Self.removeSessionFolderIfSafe(support: material.support, session: activeSessionID)
                }
            }
        }

        let sessionExistedBefore = pathExistsWithoutFollowingSymlinks(sessionDir)
        let preparedFiles = chatFiles(material)
        do {
            try writeTurnFiles(preparedFiles, to: filesDir, support: material.support, session: activeSessionID)
            validatedSessionDir = true
            createdSessionFolder = !sessionExistedBefore
        } catch {
            problem = coreText("Could not prepare chat files: %@", table: "AppMessages", error.localizedDescription)
            return nil
        }

        if owner?.isCurrent == false {
            problem = "This chat was replaced by a new one."
            return nil
        }

        if !attachments.isEmpty {
            let attachmentsExistedBefore = pathExistsWithoutFollowingSymlinks(attachmentsDir)
            do {
                try ensureSafeChatSubdirectory(attachmentsDir, under: material.support, session: activeSessionID)
                createdAttachmentsFolder = !attachmentsExistedBefore
            } catch {
                problem = coreText("Could not prepare chat files: %@", table: "AppMessages", error.localizedDescription)
                return nil
            }
        }

        switch copyChatAttachments(
            attachments,
            to: attachmentsDir,
            maxFileBytes: maxFileBytes,
            maxFilesPerMessage: maxFilesPerMessage
        ) {
        case .success(let copied):
            copiedAttachments = copied
        case .failure(let error):
            problem = error.message
            return nil
        }

        if owner?.isCurrent == false {
            problem = "This chat was replaced by a new one."
            return nil
        }

        let dirs = readDirectories(filesFolder: filesDir, material: material)
        let prompt = chatPrompt(
            material: material,
            context: context,
            filesFolder: filesDir,
            question: question,
            attachments: copiedAttachments,
            language: language
        )
        let previousTurns = turns
        let claudeModel = model
        let activeOwner = owner
        var onBackup = usingBackup
        func askAgent(_ request: String, resume: Bool, isRepair: Bool = false) async -> Result<ChatResult, ChatCommandError> {
            if !onBackup {
                let args = [material.claude.path] + chatArguments(
                    session: activeSessionID, resume: resume, model: claudeModel, dirs: dirs, prompt: request
                )
                let result = await execute(run, args: args, in: filesDir)
                let decoded = extractChatResult(result, expectedSessionID: activeSessionID)
                guard case .failure(let failure) = decoded, isQuotaProblem(failure.message), backup != nil else { return decoded }
                onBackup = true
            }
            guard activeOwner?.isCurrent != false, !Task.isCancelled, let backup else {
                return .failure(ChatCommandError(message: coreText("The read-only chat backup is unavailable.", table: "AppMessages")))
            }
            let visibleFiles = preparedFiles.keys.sorted().map { filesDir.appendingPathComponent($0).path }
            let earlier = previousTurns.filter { !$0.pending }.flatMap(\.attachments)
            let paths = visibleFiles + (earlier + copiedAttachments).map(\.path)
            let repair = isRepair ? "\n\nPrepare a complete replacement reply.\n\(request)" : ""
            let backupPrompt = chatBackupPrompt(prompt + repair, history: previousTurns, paths: paths)
            let args = backup.arguments(folder: filesDir, paths: paths)
            let input = Data(backupPrompt.utf8)
            let result = await Task.detached { backup.run(args, filesDir, input) }.value
            guard let reply = ChatBackup.reply(result) else {
                return .failure(ChatCommandError(message: ChatBackup.failureMessage(result)))
            }
            return .success(ChatResult(sessionID: activeSessionID, result: reply, isError: false))
        }

        let firstResult = await askAgent(prompt, resume: isResume)
        if owner?.isCurrent == false {
            problem = "This chat was replaced by a new one."
            return nil
        }
        let firstDecoded: ChatResult
        switch firstResult {
        case .success(let decoded):
            firstDecoded = decoded
        case .failure(let failure):
            problem = failure.message
            return nil
        }

        // Claude accepted this session ID; keep using it on subsequent turns even if this turn fails to save.
        id = activeSessionID
        sessionStarted = true

        let snapshots = material.cards.map {
            CardSnapshot(card: $0.id, shortLink: $0.shortLink, title: $0.title, desc: $0.desc, list: $0.list)
        }
        var knownRepos = Set(material.repoFolders.keys)
        knownRepos.formUnion(material.history.keys)
        var cardRepos: [String: String] = [:]
        for card in material.cards {
            if let repo = card.repo, !repo.isEmpty {
                knownRepos.insert(repo)
                cardRepos[card.id] = repo
            }
        }
        let createContext = ChatCreateContext.from(
            turns: previousTurns,
            question: question,
            screenContext: context,
            knownRepos: knownRepos,
            cards: snapshots,
            cardRepos: cardRepos
        )
        let firstEval = evaluateReply(
            firstDecoded.result,
            project: material.project,
            cards: snapshots,
            decisions: decisions,
            createContext: createContext
        )

        var chosenReply = firstEval.reply
        var chosenItems = firstEval.items
        var remainingShapeProblem: String?

        if firstEval.needsFix {
            let fixPrompt = chatFixRequest(problems: firstEval.reply.problems, refusals: firstEval.refusals)
            let fixResult = await askAgent(fixPrompt, resume: true, isRepair: true)
            if owner?.isCurrent == false {
                problem = "This chat was replaced by a new one."
                return nil
            }
            let fixDecoded: ChatResult
            switch fixResult {
            case .success(let decoded):
                fixDecoded = decoded
            case .failure(let failure):
                problem = failure.message
                return nil
            }

            let fixedEval = evaluateReply(
                fixDecoded.result,
                project: material.project,
                cards: snapshots,
                decisions: decisions,
                createContext: createContext
            )

            if !fixedEval.reply.problems.isEmpty {
                remainingShapeProblem = fixedEval.reply.problems.joined(separator: "; ")
            }

            if fixedEval.hasContent {
                chosenReply = fixedEval.reply
                var items = fixedEval.items
                if let shapeProblem = remainingShapeProblem {
                    items = withholdForShapeErrors(items, reason: shapeProblem)
                }
                let replyHasMessage = !(fixedEval.reply.answer?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
                    || !(fixedEval.reply.blocks ?? []).isEmpty
                let allowWithdraw = remainingShapeProblem == nil && replyHasMessage
                chosenItems = mergeUnresolvedRefusals(
                    from: firstEval.items,
                    into: items,
                    canWithdrawRefusal: { orig in
                        allowWithdraw && createLacksEstablishedMetadata(
                            orig.proposal,
                            cards: snapshots,
                            decisions: decisions,
                            createContext: createContext
                        )
                    }
                )
            } else if firstEval.hasContent {
                chosenReply = firstEval.reply
                var items = firstEval.items
                if !firstEval.reply.problems.isEmpty {
                    let firstShape = firstEval.reply.problems.joined(separator: "; ")
                    items = withholdForShapeErrors(items, reason: firstShape)
                }
                chosenItems = items
                if remainingShapeProblem == nil {
                    remainingShapeProblem = "The chat agent's fix reply could not be read."
                }
            } else {
                problem = remainingShapeProblem ?? "The chat agent's reply could not be read."
                return nil
            }
        } else if !firstEval.hasContent {
            let details = firstEval.reply.problems.isEmpty
                ? "The chat agent's reply could not be read."
                : firstEval.reply.problems.joined(separator: "; ")
            problem = details
            return nil
        }

        let turnItems = disambiguateIDs(chosenItems, existing: turns)
        let allProposals = turns.flatMap(\.proposals) + turnItems
        do {
            try activeStore.save(allProposals)
        } catch {
            problem = "Could not save chat proposals: \(error.localizedDescription)"
            return nil
        }

        if owner?.isCurrent == false {
            problem = "This chat was replaced by a new one."
            return nil
        }

        turnCommitted = true
        usingBackup = onBackup
        problem = remainingShapeProblem
        return ChatTurn(
            question: question,
            context: context,
            attachments: copiedAttachments,
            answer: chosenReply.answer,
            blocks: chosenReply.blocks,
            proposals: turnItems,
            backupProvider: onBackup ? "Codex" : nil,
            problem: remainingShapeProblem
        )
    }

    /// Discards the conversation, drops the session id, invalidates prior proposals,
    /// and deletes `proposals.json`. Surfaces deletion failures in `problem` so the caller can retry.
    public mutating func newChat() {
        var sessionIDsToRemove = pendingCleanupSessionIDs
        if let oldID = id, !sessionIDsToRemove.contains(oldID) {
            sessionIDsToRemove.append(oldID)
        }

        turns = []
        id = nil
        sessionStarted = false
        usingBackup = false
        working = false

        sessionTag = UUID().uuidString.lowercased()
        if let support = store?.support {
            let nextStore = ChatProposalStore(support: support, sessionTag: sessionTag, owner: owner)
            store = nextStore

            var remainingCleanup: [String] = []
            for oldID in sessionIDsToRemove {
                do {
                    try Self.removeSessionFolderIfSafe(support: support, session: oldID)
                } catch {
                    if !isConfirmedMissing(error) {
                        remainingCleanup.append(oldID)
                    }
                }
            }
            pendingCleanupSessionIDs = remainingCleanup

            do {
                try nextStore.clear()
                storeClearedForCurrentSession = true
                problem = nil
            } catch {
                storeClearedForCurrentSession = false
                problem = "Could not clear stored proposals: \(error.localizedDescription)"
            }
        } else {
            pendingCleanupSessionIDs = []
            storeClearedForCurrentSession = false
            problem = nil
        }
    }
}

// MARK: - Helpers

private struct ChatCommandError: Error {
    var message: String
}

private struct EvaluatedReply {
    var reply: ChatReply
    var items: [ChatProposalItem]
    var refusals: [ChatRefusal]

    var needsFix: Bool {
        !reply.problems.isEmpty || !refusals.isEmpty
    }

    var hasContent: Bool {
        reply.answer != nil || reply.blocks != nil || !items.isEmpty
    }
}

private func isConfirmedMissing(_ error: Error) -> Bool {
    let ns = error as NSError
    if ns.domain == NSCocoaErrorDomain &&
        (ns.code == CocoaError.fileNoSuchFile.rawValue || ns.code == CocoaError.fileReadNoSuchFile.rawValue) {
        return true
    }
    if ns.domain == NSPOSIXErrorDomain && ns.code == Int(POSIXErrorCode.ENOENT.rawValue) {
        return true
    }
    if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? NSError {
        return isConfirmedMissing(underlying)
    }
    return false
}

private func execute(_ runner: any CommandRunner, args: [String], in dir: URL) async -> CommandResult {
    await Task.detached {
        runner.run(args, in: dir)
    }.value
}

private func extractChatResult(
    _ command: CommandResult,
    expectedSessionID: String
) -> Result<ChatResult, ChatCommandError> {
    if command.status != 0 {
        if let decoded = decodeChatResult(Data(command.out.utf8)) {
            let text = decoded.result.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty {
                return .failure(ChatCommandError(message: text))
            }
        }
        let errText = command.err.trimmingCharacters(in: .whitespacesAndNewlines)
        if !errText.isEmpty {
            return .failure(ChatCommandError(message: errText))
        }
        let outText = command.out.trimmingCharacters(in: .whitespacesAndNewlines)
        if !outText.isEmpty {
            return .failure(ChatCommandError(message: outText))
        }
        return .failure(ChatCommandError(message: "The chat agent exited with status \(command.status)."))
    }

    guard let decoded = decodeChatResult(Data(command.out.utf8)) else {
        let errText = command.err.trimmingCharacters(in: .whitespacesAndNewlines)
        if !errText.isEmpty {
            return .failure(ChatCommandError(message: "Could not read the chat agent's JSON output: \(errText)"))
        }
        return .failure(ChatCommandError(message: "Could not read the chat agent's JSON output."))
    }

    if decoded.isError {
        let text = decoded.result.trimmingCharacters(in: .whitespacesAndNewlines)
        return .failure(ChatCommandError(message: text.isEmpty ? "The chat agent reported an error." : text))
    }

    guard decoded.sessionID == expectedSessionID else {
        return .failure(ChatCommandError(
            message: "The chat agent replied for session \(decoded.sessionID) instead of \(expectedSessionID)."
        ))
    }

    return .success(decoded)
}

private func evaluateReply(
    _ text: String,
    project: String,
    cards: [CardSnapshot],
    decisions: [Decision],
    createContext: ChatCreateContext
) -> EvaluatedReply {
    let reply = parseChatReply(text, credentials: Set(cards.flatMap { credentialNeeds(desc: $0.desc) }))
    var items: [ChatProposalItem] = []
    var refusals: [ChatRefusal] = []

    for proposal in reply.proposals {
        switch validate(proposal, project: project, cards: cards, decisions: decisions, createContext: createContext) {
        case .success(let checked):
            items.append(ChatProposalItem(checked: checked, state: .ready))
        case .failure(let refusal):
            let unchecked = CheckedProposal(proposal: proposal, snapshot: nil, refreshed: false)
            items.append(ChatProposalItem(checked: unchecked, state: .refused(refusal.reason)))
            refusals.append(refusal)
        }
    }

    return EvaluatedReply(reply: reply, items: items, refusals: refusals)
}

/// Withholds any `.ready` proposals from Apply when the reply still has parser shape errors after the fix run.
private func withholdForShapeErrors(_ items: [ChatProposalItem], reason: String) -> [ChatProposalItem] {
    items.map { item in
        guard case .ready = item.state else { return item }
        var withheld = item
        withheld.state = .refused("Proposal withheld because the reply still had shape errors: \(reason)")
        return withheld
    }
}

private func isPositionalProposalID(_ id: String) -> Bool {
    id.wholeMatch(of: /p[1-9][0-9]*/) != nil
}

private func sameProposalContent(_ a: ChatProposal, _ b: ChatProposal) -> Bool {
    a.kind == b.kind
        && a.card == b.card
        && a.before == b.before
        && a.after == b.after
        && a.list == b.list
        && a.title == b.title
        && a.why == b.why
}

private func normalizedCreateTitle(_ raw: String?) -> String? {
    guard let raw else { return nil }
    var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if let match = text.firstMatch(of: /^\[[^\]\n]+\][ \t]+/) {
        let rest = String(text[match.range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        if !rest.isEmpty {
            text = rest
        }
    }
    let collapsed = text.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
    return collapsed.isEmpty ? nil : collapsed
}

private func sameExplicitTarget(_ a: ChatProposal, _ b: ChatProposal) -> Bool {
    guard a.kind == b.kind else { return false }
    if a.kind == .create {
        guard let tA = normalizedCreateTitle(a.title), let tB = normalizedCreateTitle(b.title) else { return false }
        return tA == tB
    }
    guard let cA = a.card, !cA.isEmpty, let cB = b.card, !cB.isEmpty else { return false }
    return cA == cB
}

private func proposalTargetKey(_ p: ChatProposal) -> String? {
    if p.kind == .create {
        guard let t = normalizedCreateTitle(p.title) else { return nil }
        return "create:\(t)"
    }
    guard let c = p.card, !c.isEmpty else { return nil }
    return "\(p.kind.rawValue):\(c)"
}

/// Keeps original refused proposals that the fix reply dropped or left ambiguously unmatched.
/// Matches corrections by kind and target as well as ID so positional ID shifts (`p2` -> `p1`)
/// never hide an unresolved refusal.
private func mergeUnresolvedRefusals(
    from firstItems: [ChatProposalItem],
    into fixedItems: [ChatProposalItem],
    canWithdrawRefusal: (ChatProposalItem) -> Bool = { _ in false }
) -> [ChatProposalItem] {
    var claimedFixedIndices: Set<Int> = []

    // Account for unchanged `.ready` proposals carried over from the first reply first,
    // so a shifted positional ID cannot falsely claim to resolve a dropped refusal.
    for first in firstItems {
        guard case .ready = first.state else { continue }
        if let idx = fixedItems.indices.first(where: { i in
            !claimedFixedIndices.contains(i) && sameProposalContent(fixedItems[i].proposal, first.proposal)
        }) {
            claimedFixedIndices.insert(idx)
        }
    }

    let firstRefusals = firstItems.enumerated().compactMap { index, item -> (Int, ChatProposalItem)? in
        if case .refused = item.state { return (index, item) }
        return nil
    }

    var resolvedRefusalIndices: Set<Int> = []

    // Pair unchanged `.refused` proposals one-to-one against unclaimed fixed items so repeated
    // refusals (including multiple ID-less refusals on the same card) are not duplicated.
    for (refIdx, orig) in firstRefusals {
        if let idx = fixedItems.indices.first(where: { i in
            !claimedFixedIndices.contains(i) && sameProposalContent(fixedItems[i].proposal, orig.proposal)
        }) {
            claimedFixedIndices.insert(idx)
            resolvedRefusalIndices.insert(refIdx)
        }
    }

    var refusalCountsByTarget: [String: Int] = [:]
    for (refIdx, item) in firstRefusals where !resolvedRefusalIndices.contains(refIdx) {
        if let key = proposalTargetKey(item.proposal) {
            refusalCountsByTarget[key, default: 0] += 1
        }
    }

    // Pass 1: Match by ID + kind + target. Positional IDs (`p1`, `p2`, ...) also require
    // an explicit target with no competing refusal on that same (kind, target).
    for (refIdx, orig) in firstRefusals where !resolvedRefusalIndices.contains(refIdx) {
        let explicitID = !isPositionalProposalID(orig.id)
        let key = proposalTargetKey(orig.proposal)
        let uniqueTarget = key.map { refusalCountsByTarget[$0] == 1 } ?? false

        let matchingIndices = fixedItems.indices.filter { i in
            guard !claimedFixedIndices.contains(i) else { return false }
            let cand = fixedItems[i]
            guard cand.id == orig.id, cand.proposal.kind == orig.proposal.kind else { return false }
            if sameExplicitTarget(cand.proposal, orig.proposal) {
                return explicitID || uniqueTarget
            }
            // For `.create`, an explicit non-positional ID identifies the proposal even when the
            // fix rewrote its title; for other kinds, only when the original refusal lacked a target.
            if explicitID && (orig.proposal.kind == .create || key == nil) {
                return true
            }
            return false
        }

        if matchingIndices.count == 1, let match = matchingIndices.first {
            claimedFixedIndices.insert(match)
            resolvedRefusalIndices.insert(refIdx)
        }
    }

    // Pass 2: Match remaining refusals by unique (kind, explicit target) when the correction
    // changed the ID. Any ambiguous refusal stays listed.
    var remainingCountsByTarget: [String: Int] = [:]
    for (refIdx, orig) in firstRefusals where !resolvedRefusalIndices.contains(refIdx) {
        if let key = proposalTargetKey(orig.proposal) {
            remainingCountsByTarget[key, default: 0] += 1
        }
    }

    for (refIdx, orig) in firstRefusals where !resolvedRefusalIndices.contains(refIdx) {
        guard let key = proposalTargetKey(orig.proposal), remainingCountsByTarget[key] == 1 else { continue }
        let matchingIndices = fixedItems.indices.filter { i in
            !claimedFixedIndices.contains(i) && sameExplicitTarget(fixedItems[i].proposal, orig.proposal)
        }
        if matchingIndices.count == 1, let match = matchingIndices.first {
            claimedFixedIndices.insert(match)
            resolvedRefusalIndices.insert(refIdx)
        }
    }

    var result = fixedItems
    for (refIdx, orig) in firstRefusals where !resolvedRefusalIndices.contains(refIdx) {
        if canWithdrawRefusal(orig) {
            continue
        }
        result.append(orig)
    }
    return result
}

private func disambiguateIDs(_ items: [ChatProposalItem], existing turns: [ChatTurn]) -> [ChatProposalItem] {
    var used = Set(turns.flatMap { $0.proposals.map(\.id) })
    var result: [ChatProposalItem] = []
    result.reserveCapacity(items.count)

    for var item in items {
        if used.contains(item.id) {
            let base = item.id
            var suffix = 2
            var candidate = "\(base)-\(suffix)"
            while used.contains(candidate) {
                suffix += 1
                candidate = "\(base)-\(suffix)"
            }
            item.checked.proposal.id = candidate
        }
        used.insert(item.id)
        result.append(item)
    }

    return result
}

private func readDirectories(filesFolder: URL, material: ChatMaterial) -> [String] {
    var result: [String] = []
    var seen: Set<String> = []

    func append(_ path: String) {
        guard !path.isEmpty, seen.insert(path).inserted else { return }
        result.append(path)
    }

    append(filesFolder.path)
    if let vault = material.vault {
        append(vault.path)
    }
    for key in material.repoFolders.keys.sorted() {
        if let folder = material.repoFolders[key] {
            append(folder.path)
        }
    }
    return result
}

private func pathExistsWithoutFollowingSymlinks(_ url: URL) -> Bool {
    var st = stat()
    return lstat(url.path, &st) == 0
}

/// Safely removes discarded turn copies and (when created by this turn and now empty) `attachments`,
/// walking `chat/<session>/files` with `openat(..., O_NOFOLLOW)` so no symlinked parent can ever be traversed.
private func cleanupDiscardedTurnAttachments(
    copied: [ChatAttachment],
    removeEmptyAttachmentsDir: Bool,
    support: URL,
    session: String
) {
    let supportFD = open(support.path, O_RDONLY | O_DIRECTORY)
    guard supportFD >= 0 else { return }
    defer { close(supportFD) }

    let chatFD = openat(supportFD, "chat", O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
    guard chatFD >= 0 else { return }
    defer { close(chatFD) }

    let sessionFD = openat(chatFD, safeSessionSegment(session), O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
    guard sessionFD >= 0 else { return }
    defer { close(sessionFD) }

    let filesFD = openat(sessionFD, "files", O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
    guard filesFD >= 0 else { return }
    defer { close(filesFD) }

    if !copied.isEmpty {
        let attachmentsFD = openat(filesFD, "attachments", O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        if attachmentsFD >= 0 {
            defer { close(attachmentsFD) }
            for item in copied {
                let name = URL(fileURLWithPath: item.path).lastPathComponent
                guard !name.isEmpty, name != ".", name != "..", !name.contains("/") else { continue }
                _ = unlinkat(attachmentsFD, name, 0)
            }
        }
    }

    if removeEmptyAttachmentsDir {
        _ = unlinkat(filesFD, "attachments", AT_REMOVEDIR)
    }
}

/// Ensures every directory component under `<support>/chat/<session>/...` is a real directory, never a symlink.
private func ensureRealDirectorySegment(_ dir: URL) throws {
    var st = stat()
    if lstat(dir.path, &st) == 0 {
        let kind = st.st_mode & S_IFMT
        if kind == S_IFLNK {
            throw ChatStorageError(message: coreText("Refusing to use symbolic link at %@.", table: "AppMessages", dir.lastPathComponent))
        }
        if kind != S_IFDIR {
            throw ChatStorageError(message: coreText("Expected a folder at %@.", table: "AppMessages", dir.lastPathComponent))
        }
        return
    }
    let err = errno
    if err != ENOENT {
        throw ChatStorageError(message: String(cString: strerror(err)))
    }
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
    var created = stat()
    guard lstat(dir.path, &created) == 0, (created.st_mode & S_IFMT) == S_IFDIR else {
        throw ChatStorageError(message: coreText("Refusing to use symbolic link at %@.", table: "AppMessages", dir.lastPathComponent))
    }
}

private func ensureSafeChatSubdirectory(_ target: URL, under support: URL, session: String) throws {
    try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
    let chatDir = support.appendingPathComponent("chat", isDirectory: true)
    let sessionDir = ChatSession.sessionFolder(support: support, session: session)
    let filesDir = ChatSession.filesFolder(support: support, session: session)
    let attachmentsDir = ChatSession.attachmentsFolder(support: support, session: session)

    try ensureRealDirectorySegment(chatDir)
    try ensureRealDirectorySegment(sessionDir)
    try ensureRealDirectorySegment(filesDir)
    if target.standardizedFileURL == attachmentsDir.standardizedFileURL {
        try ensureRealDirectorySegment(attachmentsDir)
    }
}

private func writeTurnFiles(_ files: [String: String], to folder: URL, support: URL, session: String) throws {
    try ensureSafeChatSubdirectory(folder, under: support, session: session)

    let fm = FileManager.default
    let existing = try fm.contentsOfDirectory(atPath: folder.path)
    for entry in existing where entry != "attachments" {
        try fm.removeItem(at: folder.appendingPathComponent(entry))
    }

    for name in files.keys.sorted() {
        guard !name.isEmpty,
              name != ".",
              name != "..",
              name != "attachments",
              !name.contains("/"),
              !name.contains("\\"),
              let content = files[name]
        else { continue }
        let target = folder.appendingPathComponent(name, isDirectory: false)
        try Data(content.utf8).write(to: target, options: .atomic)
    }
}

private func safeSessionSegment(_ session: String) -> String {
    let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
    let filtered = String(session.unicodeScalars.filter { $0.isASCII && allowed.contains($0) }.map(Character.init))
    return filtered.isEmpty ? "session" : filtered
}
