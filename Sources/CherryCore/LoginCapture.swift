import Foundation
#if canImport(os)
import os
#endif
import Synchronization

/// A running sign-in command. `start` returns its stdout and stderr one line at a time; the stream ends when the output closes.
public protocol LoginProcess: Sendable {
    func start(_ args: [String], environment: [String: String]) -> AsyncStream<String>
    func write(_ text: String)
    func terminate()
    /// The exit status once the process has ended; nil while it runs.
    var exitStatus: Int32? { get }
}

public enum LoginTarget: Equatable, Sendable {
    case agent(AgentProvider)
    case github

    public var tool: ManagedTool {
        switch self {
        case .agent(.claudeAgent): .claude
        case .agent(.codex): .codex
        case .agent(.antigravity): .agy
        case .github: .gh
        }
    }
}

public enum LoginEvent: Equatable, Sendable {
    /// The official sign-in page to show inside the app.
    case open(URL)
    /// GitHub's one-time code and the page where the person types it.
    case deviceCode(String, URL)
    case connected
    case problem(OnboardingProblem)
}

/// What a sign-in needs from the outside: where each CLI is, how it signs in, and the environment it runs with.
public struct LoginTools: Sendable {
    public let path: @Sendable (ManagedTool) -> String?
    public let source: @Sendable (ManagedTool) -> LoginSource?
    public let environment: [String: String]

    public init(
        path: @escaping @Sendable (ManagedTool) -> String?,
        source: @escaping @Sendable (ManagedTool) -> LoginSource? = { toolSource($0).login },
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        self.path = path
        self.source = source
        self.environment = environment
    }
}

/// Runs a provider's or GitHub's official sign-in, hands the app its page (or GitHub's code) without the system browser,
/// and says Connected only when the provider's own status check confirms it. The command's output is read and dropped:
/// it is never kept or logged.
public final class LoginCapture: Sendable {
    public static let loginTimeout: Duration = .seconds(300)
    public static let pollInterval: Duration = .seconds(2)

    private struct State {
        var continuation: AsyncStream<LoginEvent>.Continuation?
        var process: (any LoginProcess)?
        var tasks: [Task<Void, Never>] = []
        var browserDir: URL?
        var pendingCode: String?
        var pendingDevicePage: URL?
        var opened = false
        var codeSent = false
        var finished = false
    }

    private let state = Mutex(State())
    private let log: @Sendable (String) -> Void

    public init(log: @escaping @Sendable (String) -> Void = logLoginLine) {
        self.log = log
    }

    /// Starts the sign-in for `target`. The stream ends after `.connected` or one `.problem`.
    /// `status` runs the provider's status check (`loginState`, or `gh auth status` for GitHub); `pause` waits between checks.
    public func start(
        _ target: LoginTarget,
        tools: LoginTools,
        process: any LoginProcess,
        status: @escaping @Sendable (LoginTarget) async -> AgentLoginState,
        pause: @escaping @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    ) -> AsyncStream<LoginEvent> {
        let (stream, continuation) = AsyncStream<LoginEvent>.makeStream()
        continuation.onTermination = { [weak self] reason in
            if case .cancelled = reason { self?.stop(with: nil) }
        }
        // A new start is a fresh run, so Try again can reuse this object.
        state.withLock { $0 = State(continuation: continuation, process: process) }
        let main = Task { [self] in
            await run(target, tools: tools, process: process, status: status, pause: pause)
        }
        state.withLock { $0.tasks.append(main) }
        return stream
    }

    /// Ends the sign-in on the person's request: the command stops and the stream ends with `.loginCancelled`.
    public func cancel() {
        stop(with: .problem(.loginCancelled))
    }

    private func run(
        _ target: LoginTarget,
        tools: LoginTools,
        process: any LoginProcess,
        status: @escaping @Sendable (LoginTarget) async -> AgentLoginState,
        pause: @escaping @Sendable (Duration) async -> Void
    ) async {
        guard let cli = tools.path(target.tool), let source = tools.source(target.tool) else {
            return stop(with: .problem(.loginFailed))
        }
        var environment = tools.environment
        if case let .agent(provider) = target {
            environment = agentChildEnvironment(base: environment, provider: provider)
        } else {
            environment["GH_PROMPT_DISABLED"] = "1"
            environment["GH_NO_UPDATE_NOTIFIER"] = "1"
        }
        var urlFile: URL?
        if case let .browserEnv(name) = source.urlCapture {
            guard let (dir, script, file) = makeBrowserScript() else { return stop(with: .problem(.loginFailed)) }
            let kept = state.withLock { current in
                if !current.finished { current.browserDir = dir }
                return !current.finished
            }
            guard kept else {
                try? FileManager.default.removeItem(at: dir)
                return
            }
            environment[name] = script.path
            urlFile = file
        }
        log("login started")
        let lines = process.start([cli] + source.arguments, environment: environment)
        // A cancel that came while the command was starting found nothing to stop yet.
        if isFinished { return process.terminate() }
        let reader = Task { [self] in
            for await line in lines {
                handle(line, source: source, process: process)
            }
        }
        state.withLock { $0.tasks.append(reader) }

        var elapsed = Duration.zero
        while !isFinished, !Task.isCancelled {
            await pause(Self.pollInterval)
            elapsed += Self.pollInterval
            guard !isFinished, !Task.isCancelled else { return }
            if let urlFile { readBrowserFile(urlFile, source: source) }
            switch await status(target) {
            case .connected:
                log("login connected")
                return stop(with: .connected)
            case .apiKeyLogin:
                return stop(with: .problem(.loginFailed))
            case .signedOut, .unknown:
                break
            }
            if let exit = process.exitStatus, exit != 0 { return stop(with: .problem(.loginFailed)) }
            if elapsed >= Self.loginTimeout { return stop(with: .problem(.loginTimedOut)) }
        }
    }

    private var isFinished: Bool { state.withLock { $0.finished } }

    /// One line of output: looked at for the page or the code, then dropped.
    private func handle(_ line: String, source: LoginSource, process: any LoginProcess) {
        guard let url = firstAllowedPage(in: line, allowed: source.allowedHosts) else {
            if source.urlCapture == .deviceCode, let code = deviceCode(in: line) {
                state.withLock { $0.pendingCode = code }
                emitDeviceCodeIfReady(source: source, process: process)
            }
            return
        }
        if source.urlCapture == .deviceCode {
            if let code = deviceCode(in: line) { state.withLock { $0.pendingCode = code } }
            state.withLock { $0.pendingDevicePage = url }
            emitDeviceCodeIfReady(source: source, process: process)
        } else {
            emitOpen(url, source: source, process: process)
        }
    }

    private func emitDeviceCodeIfReady(source: LoginSource, process: any LoginProcess) {
        let event: LoginEvent? = state.withLock {
            guard !$0.finished, !$0.codeSent, let code = $0.pendingCode, let page = $0.pendingDevicePage else { return nil }
            $0.codeSent = true
            $0.continuation?.yield(.deviceCode(code, page))
            return .deviceCode(code, page)
        }
        guard case let .deviceCode(_, page)? = event else { return }
        log("login url captured \(page.host ?? "")")
        if source.needsEnter { process.write("\n") }
    }

    private func emitOpen(_ url: URL, source: LoginSource, process: any LoginProcess) {
        let sent = state.withLock {
            guard !$0.finished, !$0.opened else { return false }
            $0.opened = true
            $0.continuation?.yield(.open(url))
            return true
        }
        guard sent else { return }
        log("login url captured \(url.host ?? "")")
        if source.needsEnter { process.write("\n") }
    }

    private func readBrowserFile(_ file: URL, source: LoginSource) {
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { return }
        try? FileManager.default.removeItem(at: file)
        guard let url = firstAllowedPage(in: text, allowed: source.allowedHosts) else { return }
        guard let process = state.withLock({ $0.process }) else { return }
        emitOpen(url, source: source, process: process)
    }

    /// Ends the run once: stops the command, deletes the temporary folder, then sends the last event (none when the reader left).
    private func stop(with event: LoginEvent?) {
        let ending = state.withLock { current -> (State, Bool) in
            guard !current.finished else { return (current, false) }
            current.finished = true
            let snapshot = current
            current.continuation = nil
            current.process = nil
            current.tasks = []
            current.browserDir = nil
            return (snapshot, true)
        }
        guard ending.1 else { return }
        let snapshot = ending.0
        if let process = snapshot.process, process.exitStatus == nil { process.terminate() }
        if let dir = snapshot.browserDir { try? FileManager.default.removeItem(at: dir) }
        if event == .problem(.loginCancelled) { log("login cancelled") }
        if let event { snapshot.continuation?.yield(event) }
        snapshot.continuation?.finish()
        for task in snapshot.tasks { task.cancel() }
    }
}

/// The first `https` page in `text` whose origin is one of `allowed`. `http` pages, such as the CLI's own localhost server, never match.
func firstAllowedPage(in text: String, allowed: [URL]) -> URL? {
    guard let range = text.range(of: #"https://[^\s"'<>]+"#, options: .regularExpression) else { return nil }
    var candidate = String(text[range])
    while let last = candidate.last, ".,;:)]}".contains(last) { candidate.removeLast() }
    guard let url = URL(string: candidate), url.scheme == "https", let host = url.host?.lowercased() else { return nil }
    let allowedOrigin = allowed.contains { $0.scheme == "https" && $0.host?.lowercased() == host && $0.port == url.port }
    return allowedOrigin ? url : nil
}

/// GitHub's one-time code, such as `ABCD-1234`.
func deviceCode(in line: String) -> String? {
    guard let range = line.range(of: #"(?<![A-Z0-9])[A-Z0-9]{4}-[A-Z0-9]{4}(?![A-Z0-9])"#, options: .regularExpression) else { return nil }
    return String(line[range])
}

/// A folder only this user can open, holding the program `BROWSER` names. The CLI calls it with the page as `$1`;
/// it writes the page to a file only this user can read, so no browser opens. Nil when the folder cannot be made.
func makeBrowserScript(in base: URL = FileManager.default.temporaryDirectory) -> (dir: URL, script: URL, file: URL)? {
    let manager = FileManager.default
    let dir = base.appendingPathComponent("cherry-login-\(UUID().uuidString)", isDirectory: true)
    do {
        try manager.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let script = dir.appendingPathComponent("browser")
        let file = dir.appendingPathComponent("url")
        let quoted = "'" + file.path.replacingOccurrences(of: "'", with: #"'\''"#) + "'"
        let body = """
        #!/bin/sh
        umask 077
        printf '%s\\n' "$1" > \(quoted).part && mv -f \(quoted).part \(quoted)
        """
        try Data((body + "\n").utf8).write(to: script)
        try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        return (dir, script, file)
    } catch {
        try? manager.removeItem(at: dir)
        return nil
    }
}

/// The sign-in log: fixed English lines and a host name, never the command's output.
public func logLoginLine(_ line: String) {
    #if canImport(os)
    Logger(subsystem: "app.cherryflow.mac", category: "login").notice("\(line, privacy: .public)")
    #endif
}

#if os(macOS) || os(Linux)
/// Runs the sign-in command with `Process`; stdout and stderr share one pipe, read line by line.
public final class LiveLoginProcess: LoginProcess {
    private struct State {
        var process: Process?
        var input: FileHandle?
        var exit: Int32?
    }

    private let state = Mutex(State())

    public init() {}

    public var exitStatus: Int32? { state.withLock { $0.exit } }

    public func start(_ args: [String], environment: [String: String]) -> AsyncStream<String> {
        let (stream, continuation) = AsyncStream<String>.makeStream()
        guard let executable = args.first else {
            state.withLock { $0.exit = 127 }
            continuation.finish()
            return stream
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = Array(args.dropFirst())
        process.environment = environment
        let output = Pipe()
        let input = Pipe()
        process.standardOutput = output
        process.standardError = output
        process.standardInput = input
        let buffer = Mutex(Data())
        output.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            let lines: [String] = buffer.withLock { pending in
                if chunk.isEmpty {
                    defer { pending.removeAll() }
                    return pending.isEmpty ? [] : [String(decoding: pending, as: UTF8.self)]
                }
                pending.append(chunk)
                var found: [String] = []
                while let newline = pending.firstIndex(where: { $0 == 0x0A || $0 == 0x0D }) {
                    found.append(String(decoding: pending[pending.startIndex..<newline], as: UTF8.self))
                    pending.removeSubrange(pending.startIndex...newline)
                }
                return found
            }
            for line in lines where !line.isEmpty { continuation.yield(line) }
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                continuation.finish()
            }
        }
        process.terminationHandler = { [weak self] ended in
            self?.state.withLock { $0.exit = ended.terminationStatus }
        }
        do {
            try process.run()
            state.withLock {
                $0.process = process
                $0.input = input.fileHandleForWriting
            }
        } catch {
            output.fileHandleForReading.readabilityHandler = nil
            state.withLock { $0.exit = 127 }
            continuation.finish()
        }
        // The pipe's write end lives on in the child only, so the reader sees the end of output when it exits.
        try? output.fileHandleForWriting.close()
        return stream
    }

    public func write(_ text: String) {
        let input = state.withLock { $0.input }
        try? input?.write(contentsOf: Data(text.utf8))
    }

    public func terminate() {
        let process = state.withLock { $0.process }
        if let process, process.isRunning { process.terminate() }
    }
}
#endif
