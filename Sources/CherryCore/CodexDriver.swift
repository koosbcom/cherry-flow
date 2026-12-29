import Foundation

#if os(macOS) || os(Linux)
public actor CodexDriver: AgentDriver {
    private typealias Object = [String: Any]

    private enum Method: String {
        case initialize, initialized
        case account = "account/read"
        case accountUpdated = "account/updated"
        case rateLimits = "account/rateLimits/read"
        case startThread = "thread/start"
        case resumeThread = "thread/resume"
        case startTurn = "turn/start"
        case interrupt = "turn/interrupt"
        case turnStarted = "turn/started"
        case turnCompleted = "turn/completed"
        case messageDelta = "item/agentMessage/delta"
        case itemCompleted = "item/completed"
        case question = "item/tool/requestUserInput"
        case olderQuestion = "tool/requestUserInput"
        case permissions = "item/permissions/requestApproval"
        case commandApproval = "item/commandExecution/requestApproval"
        case fileApproval = "item/fileChange/requestApproval"
        case resolved = "serverRequest/resolved"
    }

    private enum DriverError: AgentDriverProblem {
        case alreadyOpen, missingCLI, notReady, busy, noQuestion, invalidResponse, apiKey, needsChatGPT

        var errorDescription: String? {
            switch self {
            case .alreadyOpen: coreText("The Codex session is already open.", table: "CodexDriver")
            case .missingCLI: coreText("Install the Codex CLI to start a session.", table: "CodexDriver")
            case .notReady: coreText("Wait for the Codex session to open.", table: "CodexDriver")
            case .busy: coreText("Wait for the Codex turn or question to finish.", table: "CodexDriver")
            case .noQuestion: coreText("This Codex question is no longer pending.", table: "CodexDriver")
            case .invalidResponse: coreText("Codex returned an invalid app-server response.", table: "CodexDriver")
            case .apiKey: coreText("Codex is signed in with an API key. Sign in with your ChatGPT subscription.", table: "CodexDriver")
            case .needsChatGPT: coreText("Sign in to Codex with your ChatGPT subscription.", table: "CodexDriver")
            }
        }
    }

    private enum RequestID: Equatable {
        case string(String), number(Int)

        init?(_ value: Any?) {
            if let value = value as? String { self = .string(value) } else if let value = value as? Int {
                self = .number(value)
            } else { return nil }
        }

        var value: Any {
            switch self {
            case .string(let value): value
            case .number(let value): value
            }
        }
    }

    private struct Connection {
        let cwd: URL
        let model: String
        let effort: Effort
        let access: AgentAccess
        let resumeID: String?
        var firstPrompt: String?
        let process: LineProcess
        let events: AsyncStream<AgentEvent>.Continuation
    }

    private struct Turn {
        let requestID: Int
        var id: String?
        var text = ""
        var messages: [String: String] = [:]
        var lastMessageID: String?
        var interruptRequested = false
        var askedNatively = false
    }

    private struct Question {
        let localID: String
        let wireID: String
        let text: String
        let options: [String]
    }

    private struct QuestionRequest {
        let id: RequestID
        var unanswered: [Question]
        var answers: [String: [String: [String]]] = [:]
    }

    private let executable: String?
    private let environment: [String: String]
    private let requestTimeout: Duration
    private var connection: Connection?
    private var reader: Task<Void, Never>?
    private var deadline: Task<Void, Never>?
    private var nextID = 0
    private var requests: [Int: Method] = [:]
    private var threadID: String?
    private var turn: Turn?
    private var supportsNativeQuestions = false
    private var questionRequests: [QuestionRequest] = []
    private var markerID: String?
    private var interruptID: Int?
    private var quotaID: Int?
    private var quotaError: String?

    public init(
        executable: String? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        requestTimeout: Duration = .seconds(10)
    ) {
        self.executable = executable
        self.environment = agentChildEnvironment(base: environment, provider: .codex)
        self.requestTimeout = requestTimeout
    }

    deinit {
        reader?.cancel()
        deadline?.cancel()
        connection?.process.closeInput()
        connection?.events.finish()
    }

    public func start(prompt: String, cwd: URL, model: String, effort: Effort, access: AgentAccess) async throws -> AsyncStream<AgentEvent> {
        try open(cwd: cwd, model: model, effort: effort, access: access, prompt: prompt, resumeID: nil)
    }

    public func resume(sessionID: String, cwd: URL, model: String, effort: Effort, access: AgentAccess) async throws -> AsyncStream<AgentEvent> {
        try open(cwd: cwd, model: model, effort: effort, access: access, prompt: nil, resumeID: sessionID)
    }

    private func open(
        cwd: URL, model: String, effort: Effort, access: AgentAccess, prompt: String?, resumeID: String?
    ) throws -> AsyncStream<AgentEvent> {
        guard connection == nil else { throw DriverError.alreadyOpen }
        let home = environment["HOME"] ?? FileManager.default.homeDirectoryForCurrentUser.path
        guard let binary = executable ?? locateAgentCLI(.codex, home: home, path: environment["PATH"] ?? "") else {
            throw DriverError.missingCLI
        }
        let process = try LineProcess(
            executable: binary, arguments: ["-c", "model_provider=\"openai\"", "app-server"], cwd: cwd, environment: environment
        )
        let output = AsyncStream<AgentEvent>.makeStream()
        connection = Connection(
            cwd: cwd, model: model, effort: effort, access: access, resumeID: resumeID,
            firstPrompt: prompt, process: process, events: output.continuation
        )
        do {
            try request(.initialize, [
                "clientInfo": ["name": "cherry_flow", "title": "Cherry Flow", "version": appVersion],
                "capabilities": ["experimentalApi": true],
            ])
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
            await self?.processEnded(process, status: process.waitForExit())
        }
        return output.stream
    }

    public func send(_ text: String) async throws {
        guard markerID == nil else { throw DriverError.busy }
        // The supervisor can send a continuation while app-server is reopening the thread.
        if threadID == nil, connection?.resumeID != nil {
            guard connection?.firstPrompt == nil else { throw DriverError.busy }
            connection?.firstPrompt = text
            return
        }
        try startTurn(text)
    }

    public func answer(requestId: String, text: String) async throws {
        if markerID == requestId {
            try startTurn(text)
            markerID = nil
            return
        }
        guard turn?.interruptRequested == false, var pending = questionRequests.first,
              let question = pending.unanswered.first, question.localID == requestId else { throw DriverError.noQuestion }
        pending.answers[question.wireID] = ["answers": [text]]
        pending.unanswered.removeFirst()
        if pending.unanswered.isEmpty {
            try write(["id": pending.id.value, "result": ["answers": pending.answers]])
            questionRequests.removeFirst()
        } else {
            questionRequests[0] = pending
        }
        emitNextQuestion()
    }

    public func interrupt() async {
        guard turn?.interruptRequested == false, quotaID == nil else { return }
        turn?.interruptRequested = true
        interruptIfReady()
    }

    private func interruptIfReady() {
        guard turn?.interruptRequested == true, interruptID == nil,
              let threadID, let turnID = turn?.id else { return }
        do {
            let id = try request(.interrupt, ["threadId": threadID, "turnId": turnID])
            interruptID = id
            setDeadline(for: id)
        } catch {
            connection?.process.interrupt()
        }
    }

    private func startTurn(_ text: String) throws {
        guard let connection, let threadID else { throw DriverError.notReady }
        guard turn == nil else { throw DriverError.busy }
        let id = try request(.startTurn, [
            "threadId": threadID, "effort": connection.effort.rawValue,
            "input": [["type": "text", "text": text, "text_elements": []] as Object],
        ])
        turn = Turn(requestID: id)
    }

    @discardableResult
    private func request(_ method: Method, _ params: Object = [:]) throws -> Int {
        nextID += 1
        try write(["id": nextID, "method": method.rawValue, "params": params])
        requests[nextID] = method
        return nextID
    }

    private func write(_ message: Object) throws {
        guard let connection else { throw DriverError.notReady }
        let data = try JSONSerialization.data(withJSONObject: message, options: [.withoutEscapingSlashes])
        try connection.process.writeLine(String(decoding: data, as: UTF8.self))
    }

    private func receive(_ line: String, from process: LineProcess) {
        guard connection?.process === process,
              let envelope = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? Object else { return }
        do {
            if let name = envelope["method"] as? String {
                let params = envelope["params"] as? Object ?? [:]
                if let id = RequestID(envelope["id"]) {
                    try handleServerRequest(Method(rawValue: name), id: id, params: params)
                } else if let method = Method(rawValue: name) {
                    try handleNotification(method, params: params)
                }
            } else if let id = envelope["id"] as? Int, let method = requests.removeValue(forKey: id) {
                try handleReply(method, id: id, result: envelope["result"] as? Object, error: envelope["error"] as? Object)
            }
        } catch {
            emit(.error(error.localizedDescription))
            close()
        }
    }

    private func handleReply(_ method: Method, id: Int, result: Object?, error: Object?) throws {
        switch method {
        case .rateLimits:
            handleQuota(result)
        case .interrupt:
            deadline?.cancel()
            if error != nil { connection?.process.interrupt() }
        case .startTurn:
            guard turn?.requestID == id else { return }
            if let error {
                let data = error["data"] as? Object
                let info = data?["codexErrorInfo"] ?? error["codexErrorInfo"]
                failTurn(message: error["message"] as? String, info: info)
            } else if let response = result?["turn"] as? Object, let turnID = response["id"] as? String {
                turn?.id = turnID
                interruptIfReady()
            } else {
                failTurn(message: nil, info: nil)
            }
        default:
            guard let result, error == nil else { throw DriverError.invalidResponse }
            try handleOpeningReply(method, result: result)
        }
    }

    private func handleOpeningReply(_ method: Method, result: Object) throws {
        switch method {
        case .initialize:
            let prefix = (result["userAgent"] as? String)?.split(separator: " ").first
            let version = prefix?.split(separator: "/").last.flatMap { parseAgentCLIVersion(String($0)) }
            // 0.110.0 provides the toggle for native questions in the default collaboration mode.
            supportsNativeQuestions = version.map { $0.numbers >= (0, 110, 0) } ?? false
            try write(["method": Method.initialized.rawValue])
            try request(.account, ["refreshToken": false])
        case .account:
            let account = (result["account"] as? Object)?["type"] as? String
            if account == "apiKey" { throw DriverError.apiKey }
            guard account == "chatgpt" else { throw DriverError.needsChatGPT }
            try openThread()
        case .startThread, .resumeThread:
            guard let id = (result["thread"] as? Object)?["id"] as? String, !id.isEmpty else {
                throw DriverError.invalidResponse
            }
            threadID = id
            emit(.sessionID(id))
            if let prompt = connection?.firstPrompt {
                connection?.firstPrompt = nil
                try startTurn(prompt)
            }
        default:
            break
        }
    }

    private func openThread() throws {
        guard let connection else { throw DriverError.notReady }
        var params: Object = [
            "cwd": connection.cwd.path, "modelProvider": "openai", "approvalPolicy": "never",
            "sandbox": connection.access == .full ? "workspace-write" : "read-only",
        ]
        if connection.model != "default" { params["model"] = connection.model }
        // A read-only helper answers in the shape its prompt asks for; no screen shows a question it asks on its own.
        if connection.access == .readOnly {
            // Neither way of asking.
        } else if supportsNativeQuestions {
            params["config"] = ["features.default_mode_request_user_input": true]
        } else {
            params["developerInstructions"] = "When you need a user decision, put QUESTION: <question> on the last line of your response."
        }
        if let id = connection.resumeID {
            params["threadId"] = id
            try request(.resumeThread, params)
        } else {
            try request(.startThread, params)
        }
    }

    private func handleNotification(_ method: Method, params: Object) throws {
        if method == .accountUpdated, threadID != nil {
            let mode = params["authMode"] as? String
            guard mode == "chatgpt" || mode == "chatgptAuthTokens" else {
                if turn != nil { connection?.process.interrupt() }
                throw mode == "apikey" ? DriverError.apiKey : DriverError.needsChatGPT
            }
            return
        }
        guard let threadID, params["threadId"] as? String == threadID, let active = turn else { return }
        switch method {
        case .turnStarted, .turnCompleted:
            guard quotaID == nil, let update = params["turn"] as? Object, let id = update["id"] as? String,
                  active.id == nil || active.id == id else { return }
            turn?.id = id
            if method == .turnStarted {
                interruptIfReady()
            } else {
                let error = update["error"] as? Object
                switch update["status"] as? String {
                case "completed": endTurn(isError: false, allowMarker: !active.interruptRequested)
                case "interrupted": endTurn(isError: false)
                default: failTurn(message: error?["message"] as? String, info: error?["codexErrorInfo"])
                }
            }
        case .messageDelta:
            guard let item = params["itemId"] as? String, let delta = params["delta"] as? String,
                  matchesTurn(params) else { return }
            append(delta, item: item)
        case .itemCompleted:
            guard matchesTurn(params), let item = params["item"] as? Object,
                  item["type"] as? String == "agentMessage", let id = item["id"] as? String,
                  let text = item["text"] as? String else { return }
            if let streamed = active.messages[id], text.hasPrefix(streamed) {
                append(String(text.dropFirst(streamed.count)), item: id)
            } else if active.messages[id] == nil {
                append(text, item: id)
            }
            turn?.messages[id] = text
        case .resolved:
            guard let id = RequestID(params["requestId"]),
                  let index = questionRequests.firstIndex(where: { $0.id == id }) else { return }
            questionRequests.remove(at: index)
            if index == 0 { emitNextQuestion() }
        default:
            break
        }
    }

    private func matchesTurn(_ params: Object) -> Bool {
        guard let turn, let threadID, let id = params["turnId"] as? String else { return false }
        return params["threadId"] as? String == threadID && (turn.id == nil || turn.id == id)
    }

    private func append(_ text: String, item: String) {
        // Codex sends a turn as several messages with nothing between them. A new one starts on its own line, or a reader
        // of line markers misses its first line: "Checks done.F1: FIXED" kept finding F1 open for good.
        let opensMessage = turn?.messages[item]?.isEmpty ?? true
        let piece = opensMessage && !text.isEmpty && turn?.text.isEmpty == false ? "\n\n" + text : text
        turn?.messages[item, default: ""] += text
        turn?.lastMessageID = item
        turn?.text += piece
        if !text.isEmpty { emit(.text(piece)) }
    }

    private func handleServerRequest(_ method: Method?, id: RequestID, params: Object) throws {
        guard matchesTurn(params) else {
            try write(["id": id.value, "error": ["code": -32602, "message": "No matching Codex turn."]])
            return
        }
        switch method {
        case .question, .olderQuestion:
            let questions = (params["questions"] as? [Object] ?? []).compactMap { entry -> Question? in
                guard let key = entry["id"] as? String, let text = entry["question"] as? String else { return nil }
                nextID += 1
                let options = (entry["options"] as? [Object] ?? []).compactMap { $0["label"] as? String }
                return Question(localID: "codex-question-\(nextID)", wireID: key, text: text, options: options)
            }
            if questions.isEmpty {
                try write(["id": id.value, "result": ["answers": Object()]])
                return
            }
            turn?.askedNatively = true
            questionRequests.append(QuestionRequest(id: id, unanswered: questions))
            if questionRequests.count == 1 { emitNextQuestion() }
        case .permissions, .commandApproval, .fileApproval:
            let permissions = method == .permissions ? workspacePermissions(params) : [:]
            let allowed = !permissions.isEmpty
            let result: Object = method == .permissions
                ? ["permissions": permissions, "scope": "turn"]
                : ["decision": "decline"]
            try write(["id": id.value, "result": result])
            let summary = allowed
                ? coreText("Approved by Codex session access.", table: "CodexDriver")
                : coreText("Denied by Codex session access.", table: "CodexDriver")
            if let method { emit(.tool(name: method.rawValue, summary: summary)) }
        default:
            try write(["id": id.value, "error": ["code": -32601, "message": "Unsupported Codex app-server request."]])
        }
    }

    private func workspacePermissions(_ params: Object) -> Object {
        guard let connection, connection.access == .full, turn?.interruptRequested == false,
              let requested = (params["permissions"] as? Object)?["fileSystem"] as? Object else { return [:] }

        // Even explicit approval requests stay within the workspace sandbox.
        let root = connection.cwd.resolvingSymlinksInPath()
        func inWorkspace(_ path: String) -> Bool {
            guard path.hasPrefix("/"), !path.split(separator: "/").contains("..") else { return false }
            let files = FileManager.default
            var ancestor = URL(fileURLWithPath: path).standardizedFileURL
            while !files.fileExists(atPath: ancestor.path) {
                // A dangling symlink can gain a target outside the workspace.
                if (try? files.destinationOfSymbolicLink(atPath: ancestor.path)) != nil { return false }
                ancestor.deleteLastPathComponent()
            }
            return ancestor.resolvingSymlinksInPath().pathComponents.starts(with: root.pathComponents)
        }

        var granted: Object = [:]
        for key in ["read", "write"] {
            let paths = (requested[key] as? [String] ?? []).filter(inWorkspace)
            if !paths.isEmpty { granted[key] = paths }
        }
        let entries = (requested["entries"] as? [Object] ?? []).filter { entry in
            guard let path = entry["path"] as? Object, path["type"] as? String == "path",
                  let value = path["path"] as? String else { return false }
            return inWorkspace(value)
        }
        if !entries.isEmpty { granted["entries"] = entries }
        return granted.isEmpty ? [:] : ["fileSystem": granted]
    }

    private func emitNextQuestion() {
        if let question = questionRequests.first?.unanswered.first {
            emit(.question(id: question.localID, text: question.text, options: question.options))
        }
    }

    private func failTurn(message: String?, info: Any?) {
        let detail = message ?? DriverError.invalidResponse.localizedDescription
        let kind = info as? String
        guard kind == "usageLimitExceeded" || kind == "rateLimitExceeded" else {
            endTurn(isError: true, detail: detail)
            return
        }
        clearInterrupt()
        quotaError = detail
        do {
            let id = try request(.rateLimits)
            quotaID = id
            setDeadline(for: id)
        } catch {
            handleQuota(nil)
        }
    }

    private func handleQuota(_ result: Object?) {
        deadline?.cancel()
        quotaID = nil
        let limitsByID = result?["rateLimitsByLimitId"] as? [String: Object]
        let snapshot = limitsByID?["codex"] ?? result?["rateLimits"] as? Object
        let windows = ["primary", "secondary"].compactMap { snapshot?[$0] as? Object }
        let exhausted = windows.filter { ($0["usedPercent"] as? Double ?? 0) >= 100 }
        let seconds = (exhausted.isEmpty ? windows : exhausted).compactMap { $0["resetsAt"] as? Double }.max()
        emit(.quota(resetsAt: seconds.map { Date(timeIntervalSince1970: $0) }))
        endTurn(isError: true, detail: quotaError)
        quotaError = nil
    }

    private func setDeadline(for id: Int) {
        deadline?.cancel()
        deadline = Task { [weak self, requestTimeout] in
            guard (try? await Task.sleep(for: requestTimeout)) != nil else { return }
            await self?.requestTimedOut(id)
        }
    }

    private func requestTimedOut(_ id: Int) {
        guard requests.removeValue(forKey: id) != nil else { return }
        if id == interruptID {
            connection?.process.interrupt()
        } else if id == quotaID {
            handleQuota(nil)
        }
    }

    private func clearInterrupt() {
        if let interruptID {
            requests.removeValue(forKey: interruptID)
            deadline?.cancel()
            self.interruptID = nil
        }
    }

    private func endTurn(isError: Bool, detail: String? = nil, allowMarker: Bool = false) {
        guard let finished = turn else { return }
        turn = nil
        requests.removeValue(forKey: finished.requestID)
        clearInterrupt()
        questionRequests.removeAll()
        if let detail, !finished.text.isEmpty { emit(.error(detail)) }
        emit(.turnEnded(isError: isError, text: finished.text.isEmpty ? detail ?? "" : finished.text))
        guard allowMarker, connection?.access == .full, !supportsNativeQuestions, !finished.askedNatively, let item = finished.lastMessageID,
              let message = finished.messages[item] else { return }
        let prefix = "QUESTION:"
        let finalLine = message.split(whereSeparator: \.isNewline).reversed().lazy
            .map { $0.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty }
        guard let finalLine, finalLine.hasPrefix(prefix) else { return }
        let question = finalLine.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
        guard !question.isEmpty else { return }
        let id = "codex-marker-\(finished.requestID)"
        markerID = id
        emit(.question(id: id, text: question, options: []))
    }

    private func emit(_ event: AgentEvent) { connection?.events.yield(event) }

    private func processEnded(_ process: LineProcess, status: Int32) {
        guard connection?.process === process else { return }
        if quotaID != nil {
            handleQuota(nil)
        } else if turn?.interruptRequested == true {
            endTurn(isError: false)
        } else if status != 0 || turn != nil || threadID == nil {
            let message = coreText("The Codex CLI exited (status %lld).", table: "CodexDriver", Int64(status))
            if turn != nil { endTurn(isError: true, detail: message) } else { emit(.error(message)) }
        }
        close()
    }

    private func consumerEnded(_ process: LineProcess) {
        if connection?.process === process { close() }
    }

    private func close() {
        reader?.cancel()
        deadline?.cancel()
        connection?.process.closeInput()
        connection?.events.finish()
        connection = nil
        reader = nil
        deadline = nil
        requests.removeAll()
        threadID = nil
        turn = nil
        questionRequests.removeAll()
        markerID = nil
        interruptID = nil
        quotaID = nil
        quotaError = nil
    }
}
#endif
