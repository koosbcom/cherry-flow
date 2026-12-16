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
/// Like `ProcessRunner`, but stdin is a pipe that gets `input` and is then closed. It starts the child with `posix_spawn`,
/// arguments and environment byte for byte: `Process` rewrites Unicode (`Café` arrives decomposed), and a project name
/// must reach the CLI exactly as the executor sees it. An argument with NUL is refused before anything starts.
public struct ProcessInputRunner: InputCommandRunner {
    public var environment: [String: String]?
    public init(environment: [String: String]? = nil) { self.environment = environment }

    public func run(_ args: [String], input: Data, in dir: URL) -> CommandResult {
        func fail(_ text: String, _ code: Int32) -> CommandResult { CommandResult(status: code, out: "", err: text) }
        var env = environment ?? ProcessInfo.processInfo.environment
        env["GIT_TERMINAL_PROMPT"] = "0"; env["GH_PROMPT_DISABLED"] = "1"
        guard let program = args.first, !program.isEmpty else { return fail("No program to run.", 127) }
        let badEnv = env.contains { $0.key.isEmpty || $0.key.contains("=") || $0.key.utf8.contains(0) || $0.value.utf8.contains(0) }
        if badEnv || args.contains(where: { $0.utf8.contains(0) }) || dir.path.utf8.contains(0) {
            return fail("An argument or the environment holds a NUL byte, which a process cannot receive. Nothing ran.", 126)
        }
        guard let path = Self.executablePath(program, searchPath: env["PATH"], in: dir) else {
            return fail("Could not find \(program) on PATH. Nothing ran.", 127)
        }

        var inFDs: [Int32] = [-1, -1], outFDs: [Int32] = [-1, -1], errFDs: [Int32] = [-1, -1]
        func closeAll() { for fd in inFDs + outFDs + errFDs where fd >= 0 { _ = close(fd) } }
        guard pipe(&inFDs) == 0, pipe(&outFDs) == 0, pipe(&errFDs) == 0 else {
            closeAll()
            return fail("Could not open a pipe. Nothing ran.", 126)
        }
        // Close-on-exec everywhere: the child keeps only the dup2 copies on 0, 1 and 2.
        for fd in inFDs + outFDs + errFDs { _ = fcntl(fd, F_SETFD, FD_CLOEXEC) }
        #if canImport(Darwin)
        // A program that exits before reading must not kill the caller with SIGPIPE.
        _ = fcntl(inFDs[1], F_SETNOSIGPIPE, 1)
        #endif

        #if canImport(Darwin)
        var actions: posix_spawn_file_actions_t?
        #else
        var actions = posix_spawn_file_actions_t()
        #endif
        guard posix_spawn_file_actions_init(&actions) == 0 else { closeAll(); return fail("Could not set up the program. Nothing ran.", 126) }
        defer { posix_spawn_file_actions_destroy(&actions) }
        #if canImport(Darwin)
        let chdirOK = posix_spawn_file_actions_addchdir(&actions, dir.path) == 0
        #else
        let chdirOK = posix_spawn_file_actions_addchdir_np(&actions, dir.path) == 0
        #endif
        guard posix_spawn_file_actions_adddup2(&actions, inFDs[0], 0) == 0,
              posix_spawn_file_actions_adddup2(&actions, outFDs[1], 1) == 0,
              posix_spawn_file_actions_adddup2(&actions, errFDs[1], 2) == 0, chdirOK else {
            closeAll()
            return fail("Could not set up the program. Nothing ran.", 126)
        }

        let argv: [UnsafeMutablePointer<CChar>?] = args.map { strdup($0) } + [nil]
        let envp: [UnsafeMutablePointer<CChar>?] = env.keys.sorted().map { strdup("\($0)=\(env[$0]!)") } + [nil]
        defer { (argv + envp).forEach { free($0) } }
        var pid = pid_t()
        let started = posix_spawn(&pid, path, &actions, nil, argv, envp)
        _ = close(inFDs[0]); _ = close(outFDs[1]); _ = close(errFDs[1])
        inFDs[0] = -1; outFDs[1] = -1; errFDs[1] = -1
        guard started == 0 else {
            closeAll()
            return fail("Could not start \(program): \(String(cString: strerror(started))).", 127)
        }

        // Input, stdout and stderr move on their own threads, so a full pipe on one side never blocks the others.
        let group = DispatchGroup()
        let writeFD = inFDs[1], outFD = outFDs[0], errFD = errFDs[0]
        let out = DataBox(), err = DataBox()
        group.enter()
        Thread.detachNewThread {
            Self.writeAll(input, to: writeFD)
            _ = close(writeFD)
            group.leave()
        }
        for (fd, box) in [(outFD, out), (errFD, err)] {
            group.enter()
            DispatchQueue.global().async {
                box.set(Self.readAll(fd))
                _ = close(fd)
                group.leave()
            }
        }
        var status: Int32 = 0
        while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
        group.wait()
        // WIFEXITED / WEXITSTATUS by hand: Swift does not import the macros. A signal gives 128 + its number, as shells do.
        let signal = status & 0x7f
        let code = signal == 0 ? (status >> 8) & 0xff : 128 + signal
        return CommandResult(status: code, out: String(decoding: out.get(), as: UTF8.self), err: String(decoding: err.get(), as: UTF8.self))
    }

    /// Writes until done or the reader is gone. On Linux, SIGPIPE is blocked on this thread while it writes, and one
    /// left pending by EPIPE is taken back before the mask is restored, so a child that closes stdin never kills us.
    private static func writeAll(_ input: Data, to fd: Int32) {
        #if os(Linux)
        var pipeSet = sigset_t(), old = sigset_t()
        sigemptyset(&pipeSet); sigaddset(&pipeSet, SIGPIPE)
        pthread_sigmask(SIG_BLOCK, &pipeSet, &old)
        defer { pthread_sigmask(SIG_SETMASK, &old, nil) }
        #endif
        var brokenPipe = false
        input.withUnsafeBytes { raw in
            guard var p = raw.baseAddress else { return }
            var left = raw.count
            while left > 0 {
                let n = write(fd, p, left)
                if n > 0 { p += n; left -= n; continue }
                if n < 0 && errno == EINTR { continue }
                brokenPipe = n < 0 && errno == EPIPE
                return
            }
        }
        #if os(Linux)
        if brokenPipe {
            var pending = sigset_t()
            sigpending(&pending)
            if sigismember(&pending, SIGPIPE) == 1 {
                var zero = timespec(tv_sec: 0, tv_nsec: 0)
                _ = sigtimedwait(&pipeSet, nil, &zero)
            }
        }
        #else
        _ = brokenPipe
        #endif
    }

    private static func readAll(_ fd: Int32) -> Data {
        var data = Data(), buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            let n = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if n > 0 { data.append(contentsOf: buffer[0..<n]); continue }
            if n < 0 && errno == EINTR { continue }
            return data
        }
    }

    /// The program as `execvp` would find it on the child's PATH: a name with "/" is used as is. Empty and relative
    /// PATH entries are read from `dir`, the child's working folder, not from the caller's.
    static func executablePath(_ program: String, searchPath: String?, in dir: URL) -> String? {
        if program.contains("/") { return program }
        for entry in (searchPath ?? "/usr/bin:/bin").split(separator: ":", omittingEmptySubsequences: false) {
            let base = entry.isEmpty ? dir.path : entry.hasPrefix("/") ? String(entry) : dir.path + "/" + entry
            let candidate = base + "/" + program
            var isDir: ObjCBool = false
            if access(candidate, X_OK) == 0, FileManager.default.fileExists(atPath: candidate, isDirectory: &isDir), !isDir.boolValue { return candidate }
        }
        return nil
    }
}

private final class DataBox: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    func set(_ d: Data) { lock.withLock { data = d } }
    func get() -> Data { lock.withLock { data } }
}
#endif
