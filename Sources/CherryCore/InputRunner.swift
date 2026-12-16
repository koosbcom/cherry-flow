import Foundation
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

// A runner that hands the program bytes on stdin. `CommandRunner` stays without input so its fakes keep working; this
// one exists for secrets, which must never travel in argv where `ps` can see them.

public protocol InputCommandRunner: Sendable {
    func run(_ args: [String], input: Data, in dir: URL) -> CommandResult
}

#if os(macOS) || os(Linux)
/// Like `ProcessRunner`, but stdin is a pipe that gets `input` and is then closed.
public struct ProcessInputRunner: InputCommandRunner {
    public var environment: [String: String]?
    public init(environment: [String: String]? = nil) { self.environment = environment }

    public func run(_ args: [String], input: Data, in dir: URL) -> CommandResult {
        let p = Process(), inPipe = Pipe(), out = Pipe(), err = Pipe()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        p.arguments = args
        p.currentDirectoryURL = dir
        var env = environment ?? ProcessInfo.processInfo.environment
        env["GIT_TERMINAL_PROMPT"] = "0"; env["GH_PROMPT_DISABLED"] = "1"
        p.environment = env
        p.standardInput = inPipe; p.standardOutput = out; p.standardError = err
        do { try p.run() } catch { return CommandResult(status: 127, out: "", err: "\(error)") }
        let writer = inPipe.fileHandleForWriting
        #if canImport(Darwin)
        // A program that exits before reading must not kill the caller with SIGPIPE.
        _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
        #endif
        // Input, stdout and stderr move on their own threads, so a full pipe on one side never blocks the others.
        let group = DispatchGroup()
        let box = ErrBox()
        DispatchQueue.global().async(group: group) {
            try? writer.write(contentsOf: input)
            try? writer.close()
        }
        DispatchQueue.global().async(group: group) { box.set(err.fileHandleForReading.readDataToEndOfFile()) }
        let o = out.fileHandleForReading.readDataToEndOfFile()
        group.wait()
        p.waitUntilExit()
        return CommandResult(status: p.terminationStatus, out: String(decoding: o, as: UTF8.self), err: String(decoding: box.get(), as: UTF8.self))
    }
}

private final class ErrBox: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    func set(_ d: Data) { lock.withLock { data = d } }
    func get() -> Data { lock.withLock { data } }
}
#endif
