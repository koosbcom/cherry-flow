import Foundation
#if os(macOS)
import Darwin
#elseif os(Linux)
import Glibc
#endif

public enum AgentAccess: Equatable, Sendable {
    case full
    case readOnly
}

public enum AgentEvent: Equatable, Sendable {
    case sessionID(String)
    case text(String)
    case question(id: String, text: String, options: [String])
    case tool(name: String, summary: String)
    case turnEnded(isError: Bool, text: String)
    case quota(resetsAt: Date?)
    case error(String)
}

/// A driver's own refusal. Its text is written for the user and holds no CLI output, so a caller may show it.
public protocol AgentDriverProblem: LocalizedError {}

/// One driver per session. Start or resume returns its event stream for the lifetime of the session.
public protocol AgentDriver: Sendable {
    func start(prompt: String, cwd: URL, model: String, effort: Effort, access: AgentAccess) async throws -> AsyncStream<AgentEvent>
    func send(_ text: String) async throws
    func answer(requestId: String, text: String) async throws
    /// Interrupts the active provider turn.
    func interrupt() async
    func resume(sessionID: String, cwd: URL, model: String, effort: Effort, access: AgentAccess) async throws -> AsyncStream<AgentEvent>
}

public func agentDriver(for provider: AgentProvider) -> any AgentDriver {
    switch provider {
    case .claudeAgent:
        #if os(macOS) || os(Linux)
        ClaudeDriver()
        #else
        UnavailableDriver(provider: .claudeAgent)
        #endif
    case .codex:
        #if os(macOS) || os(Linux)
        CodexDriver()
        #else
        UnavailableDriver(provider: .codex)
        #endif
    case .antigravity:
        #if os(macOS) || os(Linux)
        AntigravityDriver()
        #else
        UnavailableDriver(provider: .antigravity)
        #endif
    }
}

private struct UnavailableDriver: AgentDriver {
    let provider: AgentProvider

    private struct Unavailable: AgentDriverProblem {
        let provider: AgentProvider
        var errorDescription: String? {
            coreText("The %@ session driver is not available yet.", table: "Onboarding", provider.displayName)
        }
    }

    func start(prompt: String, cwd: URL, model: String, effort: Effort, access: AgentAccess) async throws -> AsyncStream<AgentEvent> {
        throw Unavailable(provider: provider)
    }

    func send(_ text: String) async throws {
        throw Unavailable(provider: provider)
    }

    func answer(requestId: String, text: String) async throws {
        throw Unavailable(provider: provider)
    }

    func interrupt() async {}

    func resume(sessionID: String, cwd: URL, model: String, effort: Effort, access: AgentAccess) async throws -> AsyncStream<AgentEvent> {
        throw Unavailable(provider: provider)
    }
}

#if os(macOS) || os(Linux)
/// A running child with one consumer of its UTF-8 stdout lines.
public final class LineProcess: Sendable {
    public let lines: AsyncStream<String>

    private let process: Process
    private let input: FileHandle
    private let inputLock = NSLock()
    private let exit: Task<Int32, Never>

    public init(
        executable: String,
        arguments: [String],
        cwd: URL? = nil,
        environment: [String: String]? = nil
    ) throws {
        let stdin = Pipe()
        let stdout = Pipe()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.currentDirectoryURL = cwd
        process.environment = environment
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice

        let output = AsyncStream<String>.makeStream()
        let termination = AsyncStream<Int32>.makeStream()
        process.terminationHandler = { child in
            let status = child.terminationStatus
            termination.continuation.yield(child.terminationReason == .uncaughtSignal ? 128 + status : status)
            termination.continuation.finish()
        }
        let input = stdin.fileHandleForWriting
        #if os(macOS)
        guard fcntl(input.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        #endif
        try Self.run(process)

        self.process = process
        self.input = input
        lines = output.stream
        exit = Task {
            var statuses = termination.stream.makeAsyncIterator()
            return await statuses.next() ?? -1
        }
        let reader = stdout.fileHandleForReading
        DispatchQueue.global(qos: .utility).async {
            Self.readLines(from: reader, into: output.continuation)
        }
    }

    /// On Linux a child inherits the caller's blocked signals, and Dispatch blocks them all on its threads: `interrupt()` then never
    /// reaches the child. The Mac clears them itself.
    private static func run(_ process: Process) throws {
        #if os(Linux)
        var none = sigset_t(), before = sigset_t()
        sigemptyset(&none)
        pthread_sigmask(SIG_SETMASK, &none, &before)
        defer { pthread_sigmask(SIG_SETMASK, &before, nil) }
        #endif
        try launch(process)
    }

    public func writeLine(_ line: String) throws {
        try inputLock.withLock {
            try writeProcessPipe(Data((line + "\n").utf8), to: input.fileDescriptor)
        }
    }

    func closeInput() {
        inputLock.withLock { try? input.close() }
    }

    public func interrupt() {
        if process.isRunning { process.interrupt() }
    }

    public func waitForExit() async -> Int32 { await exit.value }

    private static func readLines(from reader: FileHandle, into lines: AsyncStream<String>.Continuation) {
        defer {
            try? reader.close()
            lines.finish()
        }
        var buffer = [UInt8](repeating: 0, count: 16_384)
        var pending = Data()
        while true {
            let count = buffer.withUnsafeMutableBytes { read(reader.fileDescriptor, $0.baseAddress, $0.count) }
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { break }

            var start = 0
            for end in 0..<count where buffer[end] == 0x0a {
                pending.append(contentsOf: buffer[start..<end])
                if pending.last == 0x0d { pending.removeLast() }
                lines.yield(String(decoding: pending, as: UTF8.self))
                pending.removeAll(keepingCapacity: true)
                start = end + 1
            }
            pending.append(contentsOf: buffer[start..<count])
        }
        if !pending.isEmpty { lines.yield(String(decoding: pending, as: UTF8.self)) }
    }
}
#endif
