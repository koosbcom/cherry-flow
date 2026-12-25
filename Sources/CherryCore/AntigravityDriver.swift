import Foundation

public struct AgyQuota: Equatable, Sendable {
    public struct Window: Equatable, Sendable {
        public let id: String
        public let window: String
        public let remainingFraction: Double
        public let resetsAt: Date?
    }

    public let windows: [Window]
    public var resetsAt: Date? { windows.compactMap(\.resetsAt).min() }
}

/// Parses the usage command's buckets. Multiple model groups can have the same window length.
public func agyQuota(usageJSON: String) -> AgyQuota? {
    struct Envelope: Decodable {
        struct Bucket: Decodable {
            let id: String
            let window: String
            let remainingFraction: Double?
            let resetTime: String?
            let disabled: Bool?
        }
        struct Group: Decodable { let buckets: [Bucket] }
        struct Usage: Decodable { let groups: [Group] }
        struct Command: Decodable {
            let name: String
            let data: Usage
        }
        let status: String
        let command: Command
    }

    let decoder = JSONDecoder()
    decoder.keyDecodingStrategy = .convertFromSnakeCase
    guard let usage = try? decoder.decode(Envelope.self, from: Data(usageJSON.utf8)),
          usage.status == "SUCCESS", usage.command.name == "usage" else { return nil }

    let date = ISO8601DateFormatter()
    let fractionalDate = ISO8601DateFormatter()
    fractionalDate.formatOptions.insert(.withFractionalSeconds)
    let windows = usage.command.data.groups.flatMap(\.buckets).compactMap { bucket -> AgyQuota.Window? in
        guard bucket.disabled != true, let remaining = bucket.remainingFraction else { return nil }
        let reset = bucket.resetTime.flatMap { date.date(from: $0) ?? fractionalDate.date(from: $0) }
        return .init(id: bucket.id, window: bucket.window, remainingFraction: remaining, resetsAt: reset)
    }
    return AgyQuota(windows: windows)
}

#if os(macOS) || os(Linux)
public actor AntigravityDriver: AgentDriver {
    private typealias Object = [String: Any]

    private enum DriverError: AgentDriverProblem {
        case alreadyOpen, notReady, busy, noQuestion, missingCLI, invalidResponse

        var errorDescription: String? {
            switch self {
            case .alreadyOpen: coreText("The Antigravity session is already open.", table: "AntigravityDriver")
            case .notReady: coreText("Wait for the Antigravity session to open.", table: "AntigravityDriver")
            case .busy: coreText("Wait for the current Antigravity turn to finish.", table: "AntigravityDriver")
            case .noQuestion: coreText("This Antigravity question is no longer pending.", table: "AntigravityDriver")
            case .missingCLI: coreText("Install the Antigravity CLI to start a session.", table: "AntigravityDriver")
            case .invalidResponse: coreText("Antigravity returned an invalid ACP response.", table: "AntigravityDriver")
            }
        }
    }

    private enum Request {
        case initialize, create, load(String), setModel(String), setEffort(String), prompt
    }

    private enum Question {
        case native(Any)
        case marker
    }

    private struct Turn {
        let id: Int
        var text = ""
        var toolTitles: [String: String] = [:]
        var askedNatively = false
        var cancelling = false
    }

    private struct Connection {
        let executable: String
        let cwd: URL
        let environment: [String: String]
        let access: AgentAccess
        let model: String
        let effort: Effort
        let process: LineProcess
        let events: AsyncStream<AgentEvent>.Continuation
    }

    private let executable: String?
    private let environment: [String: String]
    private let interruptTimeout: Duration
    private var recentMessages: [String]
    private var connection: Connection?
    private var reader: Task<Void, Never>?
    private var cancelTimer: Task<Void, Never>?
    private var quotaLookup: Task<Void, Never>?
    private var exitedDuringQuota = false
    private var nextID = 0
    private var requests: [Int: Request] = [:]
    private var questions: [String: Question] = [:]
    private var sessionID: String?
    private var resumeID: String?
    private var firstPrompt: String?
    private var recap: String?
    private var turn: Turn?
    private var gaveQuestionInstruction = false

    /// Recent messages let a new driver restore context when the provider cannot load an old session.
    public init(
        executable: String? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        interruptTimeout: Duration = .seconds(10),
        recentMessages: [String] = []
    ) {
        self.executable = executable
        self.environment = agentChildEnvironment(base: environment, provider: .antigravity)
        self.interruptTimeout = interruptTimeout
        self.recentMessages = recentMessages.suffix(8).map { String($0.prefix(500)) }
    }

    deinit {
        reader?.cancel()
        cancelTimer?.cancel()
        quotaLookup?.cancel()
        connection?.process.closeInput()
        connection?.events.finish()
    }

    public func start(prompt: String, cwd: URL, model: String, effort: Effort, access: AgentAccess) async throws -> AsyncStream<AgentEvent> {
        try open(cwd: cwd, model: model, effort: effort, access: access, prompt: prompt, resume: nil)
    }

    public func resume(sessionID: String, cwd: URL, model: String, effort: Effort, access: AgentAccess) async throws -> AsyncStream<AgentEvent> {
        try open(cwd: cwd, model: model, effort: effort, access: access, prompt: nil, resume: sessionID)
    }

    private func open(cwd: URL, model: String, effort: Effort, access: AgentAccess, prompt: String?, resume: String?) throws -> AsyncStream<AgentEvent> {
        guard connection == nil else { throw DriverError.alreadyOpen }
        let output = AsyncStream<AgentEvent>.makeStream()
        let home = environment["HOME"] ?? FileManager.default.homeDirectoryForCurrentUser.path
        if let risk = apiKeyRisks(provider: .antigravity, home: home).first {
            output.continuation.yield(.error(risk))
            output.continuation.finish()
            return output.stream
        }

        guard let binary = executable ?? locateAgentCLI(.antigravity, home: home, path: environment["PATH"] ?? "") else {
            throw DriverError.missingCLI
        }
        let process = try LineProcess(executable: binary, arguments: ["acp"], cwd: cwd, environment: environment)
        connection = Connection(
            executable: binary, cwd: cwd, environment: environment, access: access,
            model: model, effort: effort, process: process, events: output.continuation
        )
        firstPrompt = prompt
        resumeID = resume

        do {
            try request("initialize", params: ["protocolVersion": 1, "clientCapabilities": [:]], as: .initialize)
        } catch {
            close()
            throw error
        }
        output.continuation.onTermination = { [weak self, weak process] _ in
            guard let process else { return }
            Task { await self?.consumerEnded(process) }
        }
        reader = Task { [weak self] in
            for await line in process.lines {
                guard let self else { return }
                await self.receive(line, from: process)
            }
            guard !Task.isCancelled else { return }
            let status = await process.waitForExit()
            await self?.processEnded(process, status: status)
        }
        return output.stream
    }

    public func send(_ text: String) async throws {
        guard questions.isEmpty else { throw DriverError.busy }
        // The supervisor can send a continuation while ACP is reopening the session.
        if sessionID == nil, connection != nil, resumeID != nil {
            guard firstPrompt == nil else { throw DriverError.busy }
            firstPrompt = text
            return
        }
        try prompt(text)
    }

    public func answer(requestId: String, text: String) async throws {
        guard let question = questions[requestId] else { throw DriverError.noQuestion }
        switch question {
        case .native(let id):
            guard turn?.cancelling == false else { throw DriverError.noQuestion }
            try write(["id": id, "result": ["answer": text]])
        case .marker:
            try prompt(text)
        }
        questions.removeValue(forKey: requestId)
    }

    public func interrupt() async {
        guard let sessionID, let id = turn?.id, requests[id] != nil, turn?.cancelling == false else { return }
        turn?.cancelling = true
        do {
            try write(["method": "session/cancel", "params": ["sessionId": sessionID]])
        } catch {
            connection?.process.interrupt()
            return
        }
        cancelTimer = Task { [weak self, interruptTimeout] in
            guard (try? await Task.sleep(for: interruptTimeout)) != nil else { return }
            await self?.signalIfPromptIsActive(id)
        }
    }

    private func signalIfPromptIsActive(_ id: Int) {
        if turn?.id == id, requests[id] != nil { connection?.process.interrupt() }
    }

    private func prompt(_ text: String) throws {
        guard let sessionID else { throw DriverError.notReady }
        guard turn == nil else { throw DriverError.busy }
        var content: [[String: String]] = []
        // A read-only helper answers in the shape its prompt asks for; no screen shows a question it asks on its own.
        if !gaveQuestionInstruction, connection?.access == .full {
            content.append(["type": "text", "text": "If you need a user answer and have no dedicated question request, end your message with a single line in the form QUESTION: <question>."])
        }
        if let recap {
            content.append(["type": "text", "text": "Recent conversation for context:\n\(recap)"])
        }
        content.append(["type": "text", "text": text])
        try request("session/prompt", params: ["sessionId": sessionID, "prompt": content], as: .prompt)
        turn = Turn(id: nextID)
        gaveQuestionInstruction = true
        recap = nil
        remember("User", text: text)
    }

    private func request(_ method: String, params: Object, as kind: Request) throws {
        nextID += 1
        try write(["id": nextID, "method": method, "params": params])
        requests[nextID] = kind
    }

    private func write(_ message: Object) throws {
        guard let connection else { throw DriverError.notReady }
        var envelope = message
        envelope["jsonrpc"] = "2.0"
        let data = try JSONSerialization.data(withJSONObject: envelope, options: [.sortedKeys, .withoutEscapingSlashes])
        try connection.process.writeLine(String(decoding: data, as: UTF8.self))
    }

    private func receive(_ line: String, from process: LineProcess) {
        guard connection?.process === process,
              let envelope = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? Object,
              envelope["jsonrpc"] as? String == "2.0" else { return }
        do {
            if let method = envelope["method"] as? String {
                try handleMethod(method, params: envelope["params"] as? Object ?? [:], id: envelope["id"])
            } else if let id = envelope["id"] as? Int, let kind = requests.removeValue(forKey: id) {
                try handleReply(kind, result: envelope["result"] as? Object, error: envelope["error"] as? Object)
            }
        } catch {
            emit(.error(error.localizedDescription))
            close()
        }
    }

    private func handleReply(_ kind: Request, result: Object?, error: Object?) throws {
        if case .prompt = kind {
            cancelTimer?.cancel()
            cancelTimer = nil
            finishPrompt(result: result, error: error)
            return
        }
        guard let result, error == nil else {
            if let message = error?["message"] as? String {
                emit(.error(message))
                close()
                return
            }
            throw DriverError.invalidResponse
        }
        switch kind {
        case .initialize:
            guard result["protocolVersion"] as? Int == 1, let cwd = connection?.cwd else { throw DriverError.invalidResponse }
            var params: Object = ["cwd": cwd.path, "mcpServers": []]
            if let resumeID, (result["agentCapabilities"] as? Object)?["loadSession"] as? Bool == true {
                params["sessionId"] = resumeID
                try request("session/load", params: params, as: .load(resumeID))
            } else {
                if resumeID != nil, !recentMessages.isEmpty { recap = recentMessages.joined(separator: "\n") }
                try request("session/new", params: params, as: .create)
            }
        case .create:
            guard let id = result["sessionId"] as? String, !id.isEmpty else { throw DriverError.invalidResponse }
            try configureSession(id, result: result, setModel: true)
        case .load(let id):
            try configureSession(id, result: result, setModel: true)
        case .setModel(let id):
            try configureSession(id, result: result, setModel: false)
        case .setEffort(let id):
            try openedSession(id)
        case .prompt:
            break
        }
    }

    private func configureSession(_ id: String, result: Object, setModel: Bool) throws {
        guard let connection else { throw DriverError.notReady }
        let options = result["configOptions"] as? [Object] ?? []
        if setModel, let config = selectableConfig("model", value: connection.model, in: options) {
            try request("session/set_config_option", params: ["sessionId": id, "configId": config, "value": connection.model], as: .setModel(id))
        } else if let config = selectableConfig("thought_level", value: connection.effort.rawValue, in: options) {
            try request("session/set_config_option", params: ["sessionId": id, "configId": config, "value": connection.effort.rawValue], as: .setEffort(id))
        } else {
            try openedSession(id)
        }
    }

    private func selectableConfig(_ category: String, value: String, in options: [Object]) -> String? {
        guard !value.isEmpty, let option = options.first(where: { $0["category"] as? String == category }),
              option["currentValue"] as? String != value, let choices = option["options"] as? [Object],
              choices.contains(where: { $0["value"] as? String == value }) else { return nil }
        return option["id"] as? String
    }

    private func openedSession(_ id: String) throws {
        sessionID = id
        emit(.sessionID(id))
        if let firstPrompt {
            self.firstPrompt = nil
            try prompt(firstPrompt)
        }
    }

    private func handleMethod(_ method: String, params: Object, id: Any?) throws {
        let target = params["sessionId"] as? String
        let current = sessionID ?? resumeID
        if method == "session/update" {
            guard target != nil, target == current, let update = params["update"] as? Object else { return }
            handleUpdate(update)
            return
        }
        guard let id else { return }
        if target == current, target != nil, method == "session/request_permission" {
            try permission(params, id: id)
        } else if target == sessionID, target != nil, method == "session/request_question",
                  turn?.cancelling == false, let text = params["question"] as? String, let key = questionID(id) {
            guard questions[key] == nil else { return }
            questions[key] = .native(id)
            turn?.askedNatively = true
            emit(.question(id: key, text: text, options: params["options"] as? [String] ?? []))
        } else {
            try write(["id": id, "error": ["code": -32601, "message": "Method not supported"]])
        }
    }

    private func questionID(_ id: Any) -> String? {
        if let number = id as? Int { return String(number) }
        return id as? String
    }

    private func handleUpdate(_ update: Object) {
        switch update["sessionUpdate"] as? String {
        case "agent_message_chunk":
            guard let content = update["content"] as? Object, content["type"] as? String == "text",
                  let text = content["text"] as? String else { return }
            turn?.text += text
            emit(.text(text))
        case "tool_call", "tool_call_update":
            guard let id = update["toolCallId"] as? String else { return }
            if let title = update["title"] as? String { turn?.toolTitles[id] = title }
            let name = update["title"] as? String ?? turn?.toolTitles[id] ?? id
            emit(.tool(name: name, summary: update["status"] as? String ?? ""))
        default:
            break
        }
    }

    private func permission(_ params: Object, id: Any) throws {
        let options = params["options"] as? [Object] ?? []
        let allow = connection?.access == .full && turn?.cancelling == false
        let kinds = allow ? ["allow_once", "allow_always"] : ["reject_once", "reject_always"]
        let selection = kinds.lazy.compactMap { kind in
            options.first { $0["kind"] as? String == kind && $0["optionId"] is String }
        }.first
        var outcome = ["outcome": "cancelled"]
        if let selection, let optionID = selection["optionId"] as? String {
            outcome = ["outcome": "selected", "optionId": optionID]
        }
        try write(["id": id, "result": ["outcome": outcome]])
        let tool = params["toolCall"] as? Object
        let name = tool?["title"] as? String ?? tool?["toolCallId"] as? String
            ?? coreText("Tool", table: "AntigravityDriver")
        emit(.tool(name: name, summary: selection?["name"] as? String ?? ""))
    }

    private func finishPrompt(result: Object?, error: Object?) {
        guard let turn else { return }
        let stop = result?["stopReason"] as? String
        if turn.cancelling || stop == "cancelled" || stop == "INTERRUPTED" {
            endTurn(isError: false, allowMarker: false)
        } else if isQuotaError(error, stop: stop), let connection {
            let message = error?["message"] as? String
            quotaLookup = Task { [weak self] in
                let reset = await Self.readQuota(connection)?.resetsAt
                await self?.finishQuota(id: turn.id, reset: reset, error: message)
            }
        } else if result == nil || stop == nil {
            let message = error?["message"] as? String ?? DriverError.invalidResponse.localizedDescription
            endTurn(isError: true, detail: message, allowMarker: false)
        } else {
            endTurn(isError: false, allowMarker: stop == "end_turn")
        }
    }

    private func finishQuota(id: Int, reset: Date?, error: String?) {
        guard turn?.id == id else { return }
        quotaLookup = nil
        emit(.quota(resetsAt: reset))
        endTurn(isError: true, detail: error, allowMarker: false)
        if exitedDuringQuota { close() }
    }

    private func endTurn(isError: Bool, detail: String? = nil, allowMarker: Bool) {
        guard let finished = turn else { return }
        turn = nil
        questions.removeAll()
        if !finished.text.isEmpty { remember("Agent", text: finished.text) }
        let question = allowMarker && connection?.access == .full && !finished.askedNatively ? marker(in: finished.text) : nil
        let markerID = "agy-marker-\(finished.id)"
        if question != nil { questions[markerID] = .marker }
        emit(.turnEnded(isError: isError, text: finished.text.isEmpty ? detail ?? "" : finished.text))
        if let question { emit(.question(id: markerID, text: question, options: [])) }
    }

    private func marker(in text: String) -> String? {
        let prefix = "QUESTION:"
        let lastLine = text.split(whereSeparator: \.isNewline).reversed().lazy
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.first { !$0.isEmpty }
        guard let lastLine, lastLine.hasPrefix(prefix) else { return nil }
        let question = lastLine.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
        return question.isEmpty ? nil : question
    }

    private func remember(_ speaker: String, text: String) {
        recentMessages.append("\(speaker): \(text.prefix(500))")
        if recentMessages.count > 8 { recentMessages.removeFirst() }
    }

    private func isQuotaError(_ error: Object?, stop: String?) -> Bool {
        // ACP max_turn_requests and max_tokens describe a turn, not subscription usage.
        let data = error?["data"] as? Object
        let signals = [stop, error?["message"] as? String, error?["data"] as? String, data?["status"] as? String, data?["reason"] as? String]
        let indicators = ["quota", "rate limit", "rate_limit", "resource exhausted", "resource_exhausted", "usage limit", "capacity exhausted"]
        return error?["code"] as? Int == 429 || signals.compactMap { $0?.lowercased() }.contains { signal in
            indicators.contains { signal.contains($0) }
        }
    }

    private static func readQuota(_ connection: Connection) async -> AgyQuota? {
        guard let child = try? LineProcess(
            executable: connection.executable, arguments: ["usage", "--json"], cwd: connection.cwd, environment: connection.environment
        ) else { return nil }
        child.closeInput()
        return await withTaskGroup(of: AgyQuota?.self) { group in
            group.addTask {
                var lines: [String] = []
                for await line in child.lines { lines.append(line) }
                return agyQuota(usageJSON: lines.joined(separator: "\n"))
            }
            group.addTask {
                do { try await Task.sleep(for: .seconds(10)) } catch { return nil }
                child.interrupt()
                return nil
            }
            let quota = await group.next() ?? nil
            group.cancelAll()
            return quota
        }
    }

    private func emit(_ event: AgentEvent) { connection?.events.yield(event) }

    private func processEnded(_ process: LineProcess, status: Int32) {
        guard connection?.process === process else { return }
        if quotaLookup != nil {
            exitedDuringQuota = true
            return
        }
        if turn?.cancelling == true {
            endTurn(isError: false, allowMarker: false)
        } else if status != 0 || turn != nil || sessionID == nil {
            let message = coreText("The Antigravity CLI exited (status %lld).", table: "AntigravityDriver", Int64(status))
            emit(.error(message))
            endTurn(isError: true, detail: message, allowMarker: false)
        }
        close()
    }

    private func consumerEnded(_ process: LineProcess) {
        if connection?.process === process { close() }
    }

    private func close() {
        reader?.cancel()
        cancelTimer?.cancel()
        quotaLookup?.cancel()
        connection?.process.closeInput()
        connection?.events.finish()
        connection = nil
        reader = nil
        cancelTimer = nil
        quotaLookup = nil
        exitedDuringQuota = false
        requests.removeAll()
        questions.removeAll()
        sessionID = nil
        resumeID = nil
        firstPrompt = nil
        recap = nil
        turn = nil
        gaveQuestionInstruction = false
    }
}
#endif
