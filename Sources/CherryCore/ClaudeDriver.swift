import Foundation

#if os(macOS) || os(Linux)
actor ClaudeDriver: AgentDriver {
    private static let provider = AgentProvider.claudeAgent

    private struct Session {
        let cwd: URL
        let model: String
        let effort: Effort
        let access: AgentAccess
        let executable: String
        let events: AsyncStream<AgentEvent>.Continuation
        var id: String?
        var questionID: String?
        var acceptsRestoredAnswer: Bool
    }

    private let executableOverride: String?
    private let home: String
    private let environment: [String: String]
    private var session: Session?
    private var child: LineProcess?
    private var preparing = false
    private var interrupted = false

    init(executable: String? = nil, environment: [String: String] = ProcessInfo.processInfo.environment) {
        executableOverride = executable
        home = environment["HOME"] ?? defaultHome.path
        var safe = agentChildEnvironment(base: environment, provider: Self.provider)
        for key in [
            "ANTHROPIC_BASE_URL", "ANTHROPIC_CUSTOM_HEADERS", "CLAUDE_CODE_USE_MANTLE",
            "CLAUDE_CODE_USE_ANTHROPIC_AWS", "CLAUDE_CODE_USE_ANTHROPIC_GOOGLE_CLOUD",
            // With this set Claude Code ignores the subscription login and answers that nobody is signed in.
            "CLAUDE_CODE_PROVIDER_MANAGED_BY_HOST",
        ] {
            safe.removeValue(forKey: key)
        }
        self.environment = safe
    }

    deinit {
        child?.interrupt()
        session?.events.finish()
    }

    func start(prompt: String, cwd: URL, model: String, effort: Effort, access: AgentAccess) async throws -> AsyncStream<AgentEvent> {
        let events = try await open(id: nil, cwd: cwd, model: model, effort: effort, access: access)
        do {
            try await send(prompt)
        } catch {
            close()
            throw error
        }
        return events
    }

    // Reattach to the transcript. The next send starts a turn with --resume.
    func resume(sessionID: String, cwd: URL, model: String, effort: Effort, access: AgentAccess) async throws -> AsyncStream<AgentEvent> {
        guard !sessionID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !sessionID.hasPrefix("-") else {
            throw ClaudeDriverProblem(message: coreText("A Claude Code session ID is required to resume.", table: "ClaudeDriver"))
        }
        return try await open(id: sessionID, cwd: cwd, model: model, effort: effort, access: access)
    }

    func send(_ text: String) async throws {
        try await launch(text)
    }

    func answer(requestId: String, text: String) async throws {
        // After resume, the caller has the persisted request ID and Claude has the transcript.
        guard let session, session.questionID == requestId || (session.acceptsRestoredAnswer && !requestId.isEmpty) else {
            throw ClaudeDriverProblem(message: coreText("This Claude Code question is no longer pending.", table: "ClaudeDriver"))
        }
        try await launch(text)
    }

    func interrupt() {
        guard let child else { return }
        interrupted = true
        child.interrupt()
    }

    private func open(id: String?, cwd: URL, model: String, effort: Effort, access: AgentAccess) async throws -> AsyncStream<AgentEvent> {
        guard session == nil, child == nil, !preparing else { throw ClaudeDriverProblem.busy }
        preparing = true
        defer { preparing = false }
        try Self.checkDirectory(cwd, access: access)
        try checkSettings()
        guard let executable = executableOverride ?? locateAgentCLI(Self.provider, home: home, path: environment["PATH"] ?? "") else {
            throw ClaudeDriverProblem(message: coreText("Claude Code was not found. Install it to start a session.", table: "ClaudeDriver"))
        }
        let version = try await probe(executable, Self.provider.versionArguments, cwd: cwd)
        if let issue = agentVersionIssue(Self.provider, versionOutput: version.status == 0 ? version.output : "") {
            throw ClaudeDriverProblem(message: issue)
        }
        try Task.checkCancellation()
        let events = AsyncStream<AgentEvent>.makeStream()
        events.continuation.onTermination = { [weak self] termination in
            if case .cancelled = termination { Task { await self?.close() } }
        }
        session = Session(cwd: cwd, model: model, effort: effort, access: access, executable: executable,
                          events: events.continuation, id: id, acceptsRestoredAnswer: id != nil)
        return events.stream
    }

    private func launch(_ prompt: String) async throws {
        guard let current = session else {
            throw ClaudeDriverProblem(message: coreText("Open a Claude Code session before sending a message.", table: "ClaudeDriver"))
        }
        guard child == nil, !preparing else { throw ClaudeDriverProblem.busy }
        preparing = true
        defer { preparing = false }
        try Self.checkDirectory(current.cwd, access: current.access)
        try checkSettings()
        let login = try await probe(current.executable, Self.provider.statusArguments, cwd: current.cwd)
        guard loginState(provider: Self.provider, statusOutput: login.output, exitCode: login.status) == .connected else {
            throw ClaudeDriverProblem.subscription
        }
        try Task.checkCancellation()
        guard session != nil else { throw CancellationError() }

        let process = try LineProcess(executable: current.executable, arguments: Self.arguments(for: current, prompt: prompt),
                                      cwd: current.cwd, environment: environment)
        process.closeInput()
        child = process
        interrupted = false
        session?.questionID = nil
        session?.acceptsRestoredAnswer = false
        // A read-only helper answers in the shape its prompt asks for; no screen shows a question it asks on its own.
        let asks = session?.access == .full
        Task { [weak self] in
            var turn = ClaudeTurn(asks: asks)
            for await line in process.lines {
                let events = turn.receive(line)
                if turn.refused { process.interrupt() }
                await self?.publish(events)
                if turn.refused { break }
            }
            let status = await process.waitForExit()
            await self?.complete(turn, status: status)
        }
    }

    private func publish(_ events: [AgentEvent]) {
        for event in events { publish(event) }
    }

    private func publish(_ event: AgentEvent) {
        if case .sessionID(let id) = event { session?.id = id }
        if case .question(let id, _, _) = event { session?.questionID = id }
        session?.events.yield(event)
    }

    private func complete(_ turn: ClaudeTurn, status: Int32) {
        child = nil
        if turn.refused {
            close()
        } else if let result = turn.result {
            if result.isError, !turn.reportedQuota, isQuotaProblem(result.result) { publish(.quota(resetsAt: nil)) }
            let (text, question) = turn.splitQuestion(result.result)
            if !interrupted, !result.isError, let question {
                publish(.question(id: UUID().uuidString, text: question, options: []))
            }
            publish(.turnEnded(isError: result.isError, text: result.isError ? result.result : text))
        } else if interrupted {
            publish(.turnEnded(isError: true, text: coreText("Claude Code was interrupted.", table: "ClaudeDriver")))
        } else {
            publish(.error(coreText("Claude Code exited without a turn result (exit status %lld).", table: "ClaudeDriver", Int64(status))))
        }
    }

    private func close() {
        child?.interrupt()
        session?.events.finish()
        session = nil
    }

    private func probe(_ executable: String, _ arguments: [String], cwd: URL) async throws -> (output: String, status: Int32) {
        try Task.checkCancellation()
        let process = try LineProcess(executable: executable, arguments: arguments, cwd: cwd, environment: environment)
        process.closeInput()
        child = process
        interrupted = false
        defer { child = nil }
        let result = await withTaskCancellationHandler {
            var lines: [String] = []
            for await line in process.lines { lines.append(line) }
            return (lines.joined(separator: "\n"), await process.waitForExit())
        } onCancel: {
            process.interrupt()
        }
        try Task.checkCancellation()
        if interrupted { throw CancellationError() }
        return result
    }

    private func checkSettings() throws {
        if let risk = apiKeyRisks(provider: Self.provider, home: home).first {
            throw ClaudeDriverProblem(message: risk)
        }
    }

    private static func checkDirectory(_ cwd: URL, access: AgentAccess) throws {
        var isDirectory: ObjCBool = false
        guard cwd.isFileURL, FileManager.default.fileExists(atPath: cwd.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw ClaudeDriverProblem.invalidDirectory
        }
        if access == .full {
            let git = ProcessRunner(environment: ["PATH": "/usr/bin:/bin"])
                .run(["git", "rev-parse", "--is-inside-work-tree", "--show-prefix"], in: cwd)
            guard git.status == 0, git.out == "true\n\n" else { throw ClaudeDriverProblem.invalidDirectory }
        }
    }

    private static func arguments(for session: Session, prompt: String) -> [String] {
        var args = ["-p", "--output-format", "stream-json", "--verbose", "--setting-sources", ""]
        if let id = session.id { args += ["--resume", id] }
        if !session.model.isEmpty { args += ["--model", session.model] }
        args += ["--effort", session.effort.rawValue]

        var denied = chatDisallowedTools
        switch session.access {
        case .full:
            args += ["--permission-mode", "bypassPermissions"]
            denied = []
        case .readOnly:
            args += [
                "--restricted", "--strict-mcp-config", "--permission-mode", "dontAsk", "--permission-prompts", "none",
                "--tools", chatBuiltInTools.joined(separator: ","), "--allowedTools", chatAllowedTools.joined(separator: ","),
            ]
        }
        denied.append("AskUserQuestion")
        return args + ["--disallowedTools", denied.joined(separator: ","), "--", session.access == .full ? prompt + "\n\n" + ClaudeTurn.questionInstruction : prompt]
    }
}

private struct ClaudeDriverProblem: AgentDriverProblem {
    let message: String
    var errorDescription: String? { message }

    static var busy: Self {
        Self(message: coreText("Claude Code already has an open session or an active turn.", table: "ClaudeDriver"))
    }

    static var invalidDirectory: Self {
        Self(message: coreText("Open a valid task directory. Full access requires the root of its Git clone.", table: "ClaudeDriver"))
    }

    static var subscription: Self {
        Self(message: coreText("Claude Code needs a subscription login with no API key.", table: "ClaudeDriver"))
    }
}

private struct ClaudeTurn {
    static let questionInstruction = "If you need a reply from the user, end this turn with a single plain-text line in the form QUESTION: followed by your question."

    let asks: Bool
    private(set) var refused = false
    private(set) var reportedQuota = false
    private(set) var result: ChatResult?
    private var authenticated = false

    mutating func receive(_ line: String) -> [AgentEvent] {
        let data = Data(line.utf8)
        guard let event = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return [] }
        let type = event["type"] as? String
        let subtype = event["subtype"] as? String
        if type == "system", subtype == "init" {
            guard event["apiKeySource"] as? String == "none", let id = event["session_id"] as? String, !id.isEmpty else {
                refused = true
                return [.error(ClaudeDriverProblem.subscription.message)]
            }
            authenticated = true
            return [.sessionID(id)]
        }
        guard authenticated else { return [] }

        switch type {
        case "assistant":
            let message = event["message"] as? [String: Any]
            let content = message?["content"] as? [[String: Any]] ?? []
            return content.compactMap(contentEvent)
        case "system" where subtype == "api_retry":
            guard let limit = event["usage_limit"] as? [String: Any] else { return [] }
            reportedQuota = true
            let reset = (limit["resets_at"] as? Double).map(Date.init(timeIntervalSince1970:))
            return [.quota(resetsAt: reset)]
        case "result":
            result = decodeChatResult(data)
            if result == nil, let id = event["session_id"] as? String, let isError = event["is_error"] as? Bool {
                result = ChatResult(sessionID: id, result: "", isError: isError || (subtype?.hasPrefix("error") ?? false))
            }
            return []
        default:
            return []
        }
    }

    init(asks: Bool) { self.asks = asks }

    func splitQuestion(_ text: String) -> (text: String, question: String?) {
        guard asks else { return (text, nil) }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let lastLine = trimmed.split(whereSeparator: \.isNewline).last ?? ""
        guard lastLine.hasPrefix("QUESTION:") else { return (text, nil) }
        let question = lastLine.dropFirst("QUESTION:".count).trimmingCharacters(in: .whitespaces)
        guard !question.isEmpty else { return (text, nil) }
        let body = trimmed.dropLast(lastLine.count).trimmingCharacters(in: .newlines)
        return (body, question)
    }

    private func contentEvent(_ block: [String: Any]) -> AgentEvent? {
        switch block["type"] as? String {
        case "text":
            guard let original = block["text"] as? String else { return nil }
            let text = splitQuestion(original).text
            return text.isEmpty ? nil : .text(text)
        case "tool_use":
            guard let name = block["name"] as? String else { return nil }
            let input = block["input"] as? [String: Any]
            return .tool(name: name, summary: input?["description"] as? String ?? input?["file_path"] as? String ?? name)
        default:
            return nil
        }
    }
}
#endif
