import Foundation

// Holds one in-app chat conversation until New chat: writes fresh card and history files per turn,
// keeps one Claude session across screens, asks for at most one fix on a bad shape or refused proposal,
// and saves every checked proposal to disk before the caller can show an Apply button.

/// Lifecycle state of one proposal inside a chat turn.
public enum ChatProposalState: Codable, Equatable, Sendable {
    case ready
    case applying
    case applied
    case stale
    case refused(String)
    case failed(String)
}

/// One validated or refused proposal shown in a chat turn and persisted before display.
public struct ChatProposalItem: Codable, Equatable, Identifiable, Sendable {
    public var checked: CheckedProposal
    public var state: ChatProposalState

    public var id: String { checked.id }
    public var proposal: ChatProposal { checked.proposal }

    public init(checked: CheckedProposal, state: ChatProposalState = .ready) {
        self.checked = checked
        self.state = state
    }
}

/// Persists all proposals for the active chat session to `<support>/chat/proposals.json`.
public struct ChatProposalStore: Equatable, Sendable {
    public var support: URL

    public init(support: URL) {
        self.support = support
    }

    /// `<support>/chat/proposals.json`
    public var fileURL: URL {
        support
            .appendingPathComponent("chat", isDirectory: true)
            .appendingPathComponent("proposals.json", isDirectory: false)
    }

    /// Writes every proposal for the current session atomically.
    public func save(_ items: [ChatProposalItem]) throws {
        let folder = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(items)
        try data.write(to: fileURL, options: .atomic)
    }

    /// Loads stored proposals, or an empty list when `proposals.json` does not exist.
    public func load() throws -> [ChatProposalItem] {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return [] }
        let data = try Data(contentsOf: fileURL)
        return try JSONDecoder().decode([ChatProposalItem].self, from: data)
    }

    /// Looks up one stored proposal by id.
    public func proposal(id: String) throws -> ChatProposalItem? {
        try load().first { $0.id == id }
    }

    /// Removes `proposals.json` when present.
    public func clear() {
        try? FileManager.default.removeItem(at: fileURL)
    }
}

/// One completed question-and-answer turn in a chat session.
public struct ChatTurn: Equatable, Identifiable, Sendable {
    public var id: String
    public var question: String
    public var context: ChatScreenContext
    public var answer: String?
    public var blocks: [ExplainBlock]?
    public var proposals: [ChatProposalItem]

    public init(
        id: String = UUID().uuidString,
        question: String,
        context: ChatScreenContext,
        answer: String? = nil,
        blocks: [ExplainBlock]? = nil,
        proposals: [ChatProposalItem] = []
    ) {
        self.id = id
        self.question = question
        self.context = context
        self.answer = answer
        self.blocks = blocks
        self.proposals = proposals
    }
}

/// One in-app chat conversation, kept on a single agent session until `newChat()`.
public struct ChatSession: Equatable, Sendable {
    public var id: String?
    public var turns: [ChatTurn]
    public var working: Bool
    public var problem: String?
    public var model: String
    public var store: ChatProposalStore?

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
        self.store = support.map(ChatProposalStore.init(support:))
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

    /// Sends one question with the current screen context, reusing the session id after turn 1,
    /// running at most one fix request on a bad shape or refused proposal, and saving all proposals
    /// to `<support>/chat/proposals.json` before returning.
    public mutating func ask(
        _ question: String,
        context: ChatScreenContext,
        material: ChatMaterial,
        decisions: [Decision] = [],
        run: any CommandRunner
    ) async {
        working = true
        problem = nil
        let activeStore = ChatProposalStore(support: material.support)
        store = activeStore
        defer { working = false }

        let isResume = (id != nil && !turns.isEmpty)
        let activeSessionID = id ?? UUID().uuidString.lowercased()
        let sessionDir = Self.sessionFolder(support: material.support, session: activeSessionID)
        let filesDir = Self.filesFolder(support: material.support, session: activeSessionID)

        func cleanupUnusedSessionFolder() {
            if !isResume {
                try? FileManager.default.removeItem(at: sessionDir)
            }
        }

        do {
            try writeTurnFiles(chatFiles(material), to: filesDir)
        } catch {
            problem = "Could not prepare chat files: \(error.localizedDescription)"
            cleanupUnusedSessionFolder()
            return
        }

        let dirs = readDirectories(filesFolder: filesDir, material: material)
        let prompt = chatPrompt(material: material, context: context, filesFolder: filesDir, question: question)
        let args = [material.claude.path] + chatArguments(
            session: activeSessionID,
            resume: isResume,
            model: model,
            dirs: dirs,
            prompt: prompt
        )

        let firstResult = await execute(run, args: args, in: filesDir)
        let firstDecoded: ChatResult
        switch extractChatResult(firstResult) {
        case .success(let decoded):
            firstDecoded = decoded
        case .failure(let failure):
            problem = failure.message
            cleanupUnusedSessionFolder()
            return
        }

        var resolvedSessionID = firstDecoded.sessionID
        let snapshots = material.cards.map {
            CardSnapshot(card: $0.id, title: $0.title, desc: $0.desc, list: $0.list)
        }
        let firstEval = evaluateReply(
            firstDecoded.result,
            project: material.project,
            cards: snapshots,
            decisions: decisions
        )

        var chosen = firstEval
        if firstEval.needsFix {
            let fixPrompt = chatFixRequest(problems: firstEval.reply.problems, refusals: firstEval.refusals)
            let fixArgs = [material.claude.path] + chatArguments(
                session: resolvedSessionID,
                resume: true,
                model: model,
                dirs: dirs,
                prompt: fixPrompt
            )
            let fixResult = await execute(run, args: fixArgs, in: filesDir)
            let fixDecoded: ChatResult
            switch extractChatResult(fixResult) {
            case .success(let decoded):
                fixDecoded = decoded
            case .failure(let failure):
                problem = failure.message
                cleanupUnusedSessionFolder()
                return
            }

            resolvedSessionID = fixDecoded.sessionID
            let fixedEval = evaluateReply(
                fixDecoded.result,
                project: material.project,
                cards: snapshots,
                decisions: decisions
            )
            if fixedEval.hasContent {
                chosen = fixedEval
            } else if !firstEval.hasContent {
                let details = fixedEval.reply.problems.isEmpty
                    ? "The chat agent's reply could not be read."
                    : fixedEval.reply.problems.joined(separator: "; ")
                problem = details
                cleanupUnusedSessionFolder()
                return
            }
        } else if !chosen.hasContent {
            let details = chosen.reply.problems.isEmpty
                ? "The chat agent's reply could not be read."
                : chosen.reply.problems.joined(separator: "; ")
            problem = details
            cleanupUnusedSessionFolder()
            return
        }

        let turnItems = disambiguateIDs(chosen.items, existing: turns)
        let allProposals = turns.flatMap(\.proposals) + turnItems
        do {
            try activeStore.save(allProposals)
        } catch {
            problem = "Could not save chat proposals: \(error.localizedDescription)"
            cleanupUnusedSessionFolder()
            return
        }

        // Keep the files folder aligned with the session id returned by Claude so turn 2 replaces it and newChat removes it.
        let resolvedDir = Self.sessionFolder(support: material.support, session: resolvedSessionID)
        if resolvedDir.standardizedFileURL != sessionDir.standardizedFileURL {
            let fm = FileManager.default
            if fm.fileExists(atPath: resolvedDir.path) {
                try? fm.removeItem(at: resolvedDir)
            }
            try? fm.moveItem(at: sessionDir, to: resolvedDir)
        }

        id = resolvedSessionID
        turns.append(ChatTurn(
            question: question,
            context: context,
            answer: chosen.reply.answer,
            blocks: chosen.reply.blocks,
            proposals: turnItems
        ))
    }

    /// Discards the conversation, drops the session id, and removes stored proposals.
    public mutating func newChat() {
        if let oldID = id, let support = store?.support {
            try? FileManager.default.removeItem(at: Self.sessionFolder(support: support, session: oldID))
        }
        turns = []
        id = nil
        working = false
        problem = nil
        store?.clear()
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

private func execute(_ runner: any CommandRunner, args: [String], in dir: URL) async -> CommandResult {
    await Task.detached {
        runner.run(args, in: dir)
    }.value
}

private func extractChatResult(_ command: CommandResult) -> Result<ChatResult, ChatCommandError> {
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

    return .success(decoded)
}

private func evaluateReply(
    _ text: String,
    project: String,
    cards: [CardSnapshot],
    decisions: [Decision]
) -> EvaluatedReply {
    let reply = parseChatReply(text)
    var items: [ChatProposalItem] = []
    var refusals: [ChatRefusal] = []

    for proposal in reply.proposals {
        switch validate(proposal, project: project, cards: cards, decisions: decisions) {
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

private func writeTurnFiles(_ files: [String: String], to folder: URL) throws {
    let fm = FileManager.default
    if fm.fileExists(atPath: folder.path) {
        try fm.removeItem(at: folder)
    }
    try fm.createDirectory(at: folder, withIntermediateDirectories: true)

    for name in files.keys.sorted() {
        guard !name.isEmpty,
              name != ".",
              name != "..",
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
