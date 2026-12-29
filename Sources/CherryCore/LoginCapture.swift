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
    /// Stops a command that ignored `terminate`.
    func forceStop()
}

extension LoginProcess {
    public func forceStop() { terminate() }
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
    /// Where the `BROWSER` program's folder is made; nil for the system's temporary folder.
    public let scratch: URL?

    public init(
        path: @escaping @Sendable (ManagedTool) -> String?,
        source: @escaping @Sendable (ManagedTool) -> LoginSource? = { toolSource($0).login },
        environment: [String: String] = ProcessInfo.processInfo.environment,
        scratch: URL? = nil
    ) {
        self.path = path
        self.source = source
        self.environment = environment
        self.scratch = scratch
    }
}

/// Runs a provider's or GitHub's official sign-in, hands the app its page (or GitHub's code) without the system browser,
/// and says Connected only when the provider's own status check confirms it. The command's output is read and dropped:
/// it is never kept or logged. One instance runs one sign-in: Try again makes a new `LoginCapture` and a new process.
public final class LoginCapture: Sendable {
    public static let loginTimeout: Duration = .seconds(300)
    public static let pollInterval: Duration = .seconds(2)

    private let attempt = Mutex<LoginAttempt?>(nil)
    private let log: @Sendable (String) -> Void

    public init(log: @escaping @Sendable (String) -> Void = logLoginLine) {
        self.log = log
    }

    /// Time on a monotonic clock, for `now`.
    public static func monotonicNow() -> Duration { ContinuousClock.now - clockOrigin }
    private static let clockOrigin = ContinuousClock.now

    /// Starts the sign-in for `target`. The stream ends after `.connected` or one `.problem`. A second call on the same
    /// instance launches nothing, leaves the first sign-in alone and returns a stream with only `.loginFailed`.
    /// `status` runs the provider's status check (`loginState`, or `gh auth status` for GitHub); `pause` waits and `now` reads
    /// the same clock, so the 5 minutes run from this call.
    public func start(
        _ target: LoginTarget,
        tools: LoginTools,
        process: any LoginProcess,
        status: @escaping @Sendable (LoginTarget) async -> AgentLoginState,
        pause: @escaping @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) },
        now: @escaping @Sendable () -> Duration = LoginCapture.monotonicNow
    ) -> AsyncStream<LoginEvent> {
        let deadline = now() + Self.loginTimeout
        let (stream, continuation) = AsyncStream<LoginEvent>.makeStream()
        let fresh = LoginAttempt(continuation: continuation, process: process, log: log)
        let isFirst = attempt.withLock { slot in
            guard slot == nil else { return false }
            slot = fresh
            return true
        }
        guard isFirst else {
            continuation.yield(.problem(.loginFailed))
            continuation.finish()
            return stream
        }
        continuation.onTermination = { [weak fresh] reason in
            if case .cancelled = reason { fresh?.stop(with: nil) }
        }
        fresh.begin(target, tools: tools, status: status, pause: pause, now: now, deadline: deadline)
        return stream
    }

    /// Ends the sign-in on the person's request: the command stops and the stream ends with `.loginCancelled`.
    public func cancel() {
        attempt.withLock { $0 }?.stop(with: .problem(.loginCancelled))
    }

    /// Returns once the sign-in has ended: its status checks have returned and its command has exited. A command still
    /// running 5 seconds after it was stopped is killed; after 10 seconds this returns anyway.
    public func ended() async {
        await attempt.withLock { $0 }?.ended()
    }
}

/// The one sign-in of a `LoginCapture`, from `start` to its last event.
private final class LoginAttempt: Sendable {
    private struct State {
        var continuation: AsyncStream<LoginEvent>.Continuation?
        var tasks: [Task<Void, Never>] = []
        var browserDir: URL?
        var launched = false
        var pendingCode: String?
        var pendingDevicePage: URL?
        var opened = false
        var codeSent = false
        var finished = false
    }

    private let state: Mutex<State>
    /// Every task the attempt started, the status checks included; kept after `stop` so `ended` can wait for them.
    private let work = Mutex<[Task<Void, Never>]>([])
    private let process: any LoginProcess
    private let log: @Sendable (String) -> Void

    init(continuation: AsyncStream<LoginEvent>.Continuation, process: any LoginProcess, log: @escaping @Sendable (String) -> Void) {
        state = Mutex(State(continuation: continuation))
        self.process = process
        self.log = log
    }

    func begin(
        _ target: LoginTarget,
        tools: LoginTools,
        status: @escaping @Sendable (LoginTarget) async -> AgentLoginState,
        pause: @escaping @Sendable (Duration) async -> Void,
        now: @escaping @Sendable () -> Duration,
        deadline: Duration
    ) {
        let main = Task { [self] in
            await run(target, tools: tools, status: status, pause: pause, now: now, deadline: deadline)
        }
        work.withLock { $0.append(main) }
        let kept = state.withLock { current in
            if !current.finished { current.tasks.append(main) }
            return !current.finished
        }
        if !kept { main.cancel() }
    }

    private var isFinished: Bool { state.withLock { $0.finished } }

    private func run(
        _ target: LoginTarget,
        tools: LoginTools,
        status: @escaping @Sendable (LoginTarget) async -> AgentLoginState,
        pause: @escaping @Sendable (Duration) async -> Void,
        now: @escaping @Sendable () -> Duration,
        deadline: Duration
    ) async {
        guard !isFinished else { return }
        // Finding the CLI counts against the 5 minutes too.
        let lookup = await beforeDeadline(deadline, pause: pause, now: now) { () -> (String, LoginSource)? in
            guard let cli = tools.path(target.tool), let source = tools.source(target.tool) else { return nil }
            return (cli, source)
        }
        guard !isFinished else { return }
        guard let found = lookup, now() < deadline else { return stop(with: .problem(.loginTimedOut)) }
        guard let (cli, source) = found else { return stop(with: .problem(.loginFailed)) }
        var environment = tools.environment
        if case let .agent(provider) = target {
            environment = agentChildEnvironment(base: environment, provider: provider)
        } else {
            environment["GH_PROMPT_DISABLED"] = "1"
            environment["GH_NO_UPDATE_NOTIFIER"] = "1"
        }
        var urlFile: URL?
        if case let .browserEnv(name) = source.urlCapture {
            guard let (dir, script, file) = makeBrowserScript(in: tools.scratch ?? FileManager.default.temporaryDirectory) else { return stop(with: .problem(.loginFailed)) }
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
        // Launching under the lock means a cancel lands either before (no child at all) or after (the child is stopped).
        // Never launch once the 5 minutes are over.
        if now() >= deadline { return stop(with: .problem(.loginTimedOut)) }
        let launched: AsyncStream<String>? = state.withLock { current -> AsyncStream<String>? in
            guard !current.finished, now() < deadline else { return nil }
            current.launched = true
            return process.start([cli] + source.arguments, environment: environment)
        }
        guard let lines = launched else { return stop(with: .problem(.loginTimedOut)) }
        log("login started")
        let reader = Task { [self] in
            for await line in lines {
                handle(line, source: source)
            }
        }
        work.withLock { $0.append(reader) }
        let kept = state.withLock { current in
            if !current.finished { current.tasks.append(reader) }
            return !current.finished
        }
        guard kept else { return reader.cancel() }

        while !isFinished, !Task.isCancelled {
            if now() >= deadline { return stop(with: .problem(.loginTimedOut)) }
            await pause(min(Self.pollInterval, max(deadline - now(), .zero)))
            guard !isFinished, !Task.isCancelled else { return }
            if let urlFile { readBrowserFile(urlFile, source: source) }
            // An exit with an error before the check settles the attempt, whatever the status says afterwards.
            if let exit = process.exitStatus, exit != 0 { return stop(with: .problem(.loginFailed)) }
            if now() >= deadline { return stop(with: .problem(.loginTimedOut)) }
            let checked = await beforeDeadline(deadline, pause: pause, now: now) { await status(target) }
            guard !isFinished, !Task.isCancelled else { return }
            // A confirmation that arrives after the 5 minutes is too late.
            guard let checked, now() < deadline else { return stop(with: .problem(.loginTimedOut)) }
            switch checked {
            case .connected:
                // The command failing while the check ran still wins over the confirmation.
                if let exit = process.exitStatus, exit != 0 { return stop(with: .problem(.loginFailed)) }
                return stop(with: .connected)
            case .apiKeyLogin:
                return stop(with: .problem(.loginFailed))
            case .signedOut, .unknown:
                break
            }
        }
    }

    private static let pollInterval = LoginCapture.pollInterval

    /// The operation's result, or nil when the deadline passes first: a lookup or check that hangs cannot keep the attempt open.
    private func beforeDeadline<Value: Sendable>(
        _ deadline: Duration,
        pause: @escaping @Sendable (Duration) async -> Void,
        now: @escaping @Sendable () -> Duration,
        operation: @escaping @Sendable () async -> Value
    ) async -> Value? {
        let race = Mutex<(done: Bool, tasks: [Task<Void, Never>])>((false, []))
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Value?, Never>) in
                let finish: @Sendable (Value?) -> Void = { result in
                    let others: [Task<Void, Never>]? = race.withLock { current in
                        guard !current.done else { return nil }
                        current.done = true
                        return current.tasks
                    }
                    guard let others else { return }
                    for task in others { task.cancel() }
                    continuation.resume(returning: result)
                }
                let work = Task { finish(await operation()) }
                self.work.withLock { $0.append(work) }
                let timer = Task {
                    while !Task.isCancelled, now() < deadline {
                        await pause(max(deadline - now(), .zero))
                    }
                    finish(nil)
                }
                let late = race.withLock { current -> Bool in
                    current.tasks = [work, timer]
                    return current.done
                }
                if late { work.cancel(); timer.cancel() }
            }
        } onCancel: {
            let tasks = race.withLock { $0.tasks }
            for task in tasks { task.cancel() }
        }
    }

    /// One line of output: looked at for the page or the code, then dropped.
    private func handle(_ line: String, source: LoginSource) {
        // Colours some CLIs print even into a pipe would end up inside the page or the code.
        let line = line.replacingOccurrences(of: "\u{1B}\\[[0-9;]*[A-Za-z]", with: "", options: .regularExpression)
        guard let url = firstAllowedPage(in: line, allowed: source.allowedHosts) else {
            if source.urlCapture == .deviceCode, let code = deviceCode(in: line) {
                state.withLock { $0.pendingCode = code }
                emitDeviceCodeIfReady(source: source)
            }
            return
        }
        if source.urlCapture == .deviceCode {
            if let code = deviceCode(in: line) { state.withLock { $0.pendingCode = code } }
            state.withLock { $0.pendingDevicePage = url }
            emitDeviceCodeIfReady(source: source)
        } else {
            emitOpen(url, source: source)
        }
    }

    private func emitDeviceCodeIfReady(source: LoginSource) {
        let page: URL? = state.withLock {
            guard !$0.finished, !$0.codeSent, let code = $0.pendingCode, let page = $0.pendingDevicePage else { return nil }
            $0.codeSent = true
            $0.continuation?.yield(.deviceCode(code, page))
            return page
        }
        guard let page else { return }
        log("login url captured \(page.host ?? "")")
        if source.needsEnter { process.write("\n") }
    }

    private func emitOpen(_ url: URL, source: LoginSource) {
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
        emitOpen(url, source: source)
    }

    /// Waits for every task the attempt started, then for its command to exit, killing it if it takes too long.
    func ended() async {
        while true {
            let tasks = work.withLock { list -> [Task<Void, Never>] in
                defer { list = [] }
                return list
            }
            if tasks.isEmpty { break }
            for task in tasks { await task.value }
        }
        guard state.withLock({ $0.launched }) else { return }
        let start = ContinuousClock.now
        var killed = false
        while process.exitStatus == nil {
            let waited = ContinuousClock.now - start
            if waited > .seconds(10) { return }
            if !killed, waited > .seconds(5) {
                process.forceStop()
                killed = true
            }
            // Never cut short: the wait is what keeps the command from writing after the caller moves on.
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(25)) { done.resume() }
            }
        }
    }

    /// Ends the attempt once: stops its command, deletes its temporary folder, then sends the last event (none when the reader left).
    func stop(with event: LoginEvent?) {
        let snapshot: State? = state.withLock { current in
            guard !current.finished else { return nil }
            current.finished = true
            let snapshot = current
            current.continuation = nil
            current.tasks = []
            current.browserDir = nil
            return snapshot
        }
        guard let snapshot else { return }
        if snapshot.launched, process.exitStatus == nil { process.terminate() }
        if let dir = snapshot.browserDir { try? FileManager.default.removeItem(at: dir) }
        switch event {
        case .connected?: log("login connected")
        case .problem(.loginCancelled)?: log("login cancelled")
        default: break
        }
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

/// A one-time code: GitHub's, such as `ABCD-1234`, or Codex's device code, such as `ABC1-2DEF3`.
func deviceCode(in line: String) -> String? {
    guard let range = line.range(of: #"(?<![A-Z0-9])[A-Z0-9]{4}-[A-Z0-9]{4,5}(?![A-Z0-9])"#, options: .regularExpression) else { return nil }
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
/// One instance launches one child: its exit status, pipes and termination callback belong to that child alone.
public final class LiveLoginProcess: LoginProcess {
    private struct State {
        var process: Process?
        var input: FileHandle?
        var exit: Int32?
        var started = false
    }

    private let state = Mutex(State())
    /// The folder the command runs in; nil keeps the app's own (`--onboarding-test` passes the test home).
    public let directory: URL?

    public init(directory: URL? = nil) {
        self.directory = directory
    }

    public var exitStatus: Int32? { state.withLock { $0.exit } }

    public func start(_ args: [String], environment: [String: String]) -> AsyncStream<String> {
        let (stream, continuation) = AsyncStream<String>.makeStream()
        // A second start returns an ended stream and launches nothing.
        let isFirst = state.withLock { current in
            defer { current.started = true }
            return !current.started
        }
        guard isFirst else {
            continuation.finish()
            return stream
        }
        guard let executable = args.first else {
            state.withLock { $0.exit = 127 }
            continuation.finish()
            return stream
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = Array(args.dropFirst())
        process.environment = environment
        if let directory { process.currentDirectoryURL = directory }
        let output = Pipe()
        let input = Pipe()
        process.standardOutput = output
        process.standardError = output
        process.standardInput = input
        let buffer = Mutex(Data())
        let take: @Sendable (Data) -> Void = { chunk in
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
        }
        #if canImport(Darwin)
        output.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            take(chunk)
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                continuation.finish()
            }
        }
        #endif
        process.terminationHandler = { [weak self] ended in
            self?.state.withLock { $0.exit = ended.terminationStatus }
        }
        #if canImport(Darwin)
        // A write after the child closed its input fails with EPIPE instead of killing the app.
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        #else
        _ = LiveLoginProcess.ignoreBrokenPipe
        #endif
        do {
            state.withLock {
                $0.process = process
                $0.input = input.fileHandleForWriting
            }
            try launch(process)
        } catch {
            output.fileHandleForReading.readabilityHandler = nil
            state.withLock { $0.exit = 127 }
            continuation.finish()
        }
        // These ends live on in the child only: the reader sees the end of output when it exits,
        // and a write fails cleanly once it closes its input.
        try? output.fileHandleForWriting.close()
        try? input.fileHandleForReading.close()
        #if !canImport(Darwin)
        // On Linux a readability handler can miss the end of output while other processes start, and the stream never ends.
        let reader = output.fileHandleForReading
        Thread.detachNewThread {
            while true {
                let chunk = reader.availableData
                take(chunk)
                if chunk.isEmpty { break }
            }
            continuation.finish()
        }
        #endif
        return stream
    }

    #if !canImport(Darwin)
    // Linux has no per-descriptor switch, so a closed pipe's signal is ignored for the process once.
    private static let ignoreBrokenPipe: Void = { _ = signal(SIGPIPE, SIG_IGN) }()
    #endif

    public func write(_ text: String) {
        let input = state.withLock { $0.input }
        try? input?.write(contentsOf: Data(text.utf8))
    }

    public func terminate() {
        let process = state.withLock { $0.process }
        if let process, process.isRunning { process.terminate() }
    }

    public func forceStop() {
        let process = state.withLock { $0.process }
        if let process, process.isRunning { kill(process.processIdentifier, SIGKILL) }
    }
}
#endif
