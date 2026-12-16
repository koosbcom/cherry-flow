import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// `cherry-flow run`: the agent names a credential, the executor (outside the model's reach) reads its value at run time,
// puts it only in the environment of that one command and masks it in the command's output.

/// What `cherry-flow run` does for one card.
///
/// Guaranteed: the granted values go only into the child's environment, never into the app's, the thread's or another
/// command's environment, nor into a log, a file or an argument; every other credential name known to any project is
/// removed from the child's environment; the value is read from the vault for each command, so a changed value counts
/// from the next command on.
///
/// Not guaranteed: (a) any code that receives the value can reveal it in a changed form (base64, hex, reversed, split),
/// because masking covers only direct, ordinary printing; (b) nothing stops the command from sending the value to any
/// host: there is no per-credential host allowlist.
public enum CredentialRunPlan: Equatable, Sendable {
    /// Run with this environment; `secrets` are the values to mask in the output.
    case run(env: [String: String], secrets: [String])
    /// Run nothing. `code` is the exit code (3 refused, 4 the vault or the index failed); `message` never holds a value.
    case refuse(code: Int32, message: String)
}

/// Decides what one command for a card gets. `card` is the card's description (its contract, with the `Needs access:`
/// line), `list` the list it is in and `project` its stored project name. The environment is `baseEnv` without any
/// credential name the index holds for any project (nor any name the card asks for), plus only the granted names.
public func credentialRunPlan(card: String, list: String, project: String, vault: any CredentialVault, index: CredentialIndex, baseEnv: [String: String]) -> CredentialRunPlan {
    // The list decides first, so a card out of Doing is refused (3) whatever state the index or the vault is in.
    switch credentialGrant(project: project, list: list, desc: card, vault: vault) {
    case .granted(let values):
        let known: [String: [String]]
        do { known = try index.load() } catch {
            return .refuse(code: 4, message: SecretMasker.mask("Could not read the credential names index. Nothing ran.", secrets: Array(values.values)))
        }
        // An environment variable is a C string: a NUL byte would cut the value, so it never reaches a command.
        if let name = values.keys.sorted().first(where: { values[$0]!.utf8.contains(0) }) {
            return .refuse(code: 4, message: SecretMasker.mask("Credential \(name) holds a NUL byte, which an environment variable cannot carry. Nothing ran.", secrets: Array(values.values)))
        }
        var env = baseEnv
        for name in known.values.joined() { env[name] = nil }
        for name in credentialNeeds(desc: card) { env[name] = nil }
        for (name, value) in values { env[name] = value }
        return .run(env: env, secrets: values.keys.sorted().compactMap { values[$0] })
    case .notBuilding(let list):
        return .refuse(code: 3, message: "Credentials go only to a card in Doing; this one is in \(list). Nothing ran.")
    case .missing(let names):
        return .refuse(code: 3, message: names.map { "Credential \($0) is not saved for project \(project) yet. The card waits for access." }.joined(separator: "\n"))
    case .keychainFailed(let name, let status):
        return .refuse(code: 4, message: "Keychain failed reading \(name) (status \(status)). Nothing ran.")
    }
}

/// Runs one command with its own environment and hands its output back masked. See `CredentialRunPlan` for what is and
/// is not guaranteed: masking covers direct, ordinary printing only, and nothing limits where the command sends a value.
public protocol MaskedSpawner: Sendable {
    /// Runs `args` (the first is the program, looked up on the child's `PATH`) with exactly `env`, stdin inherited.
    /// Every chunk of stdout and stderr goes through its own `SecretMasker` for `secrets`. Returns the child's exit code.
    func spawn(_ args: [String], env: [String: String], secrets: [String], stdout: @escaping (Data) -> Void, stderr: @escaping (Data) -> Void) -> Int32
}

/// The real spawner: `posix_spawn` with the program, arguments and environment byte for byte (`Process` would rewrite
/// Unicode in the environment, and `/usr/bin/env` would read a program name with `=` as a variable), one pipe and one
/// `SecretMasker` per output stream, stdin inherited. Masking and its limits are those of `CredentialRunPlan`.
public struct ProcessMaskedSpawner: MaskedSpawner {
    public init() {}

    public func spawn(_ args: [String], env: [String: String], secrets: [String], stdout: @escaping (Data) -> Void, stderr: @escaping (Data) -> Void) -> Int32 {
        func fail(_ text: String, _ code: Int32) -> Int32 {
            stderr(Data((SecretMasker.mask(text, secrets: secrets) + "\n").utf8))
            return code
        }
        guard let program = args.first, !program.isEmpty else { return 2 }
        // C strings end at NUL, and a name with "=" would change another variable: refuse both before anything starts.
        let badEnv = env.contains { $0.key.isEmpty || $0.key.contains("=") || $0.key.utf8.contains(0) || $0.value.utf8.contains(0) }
        if badEnv || args.contains(where: { $0.utf8.contains(0) }) {
            return fail("The command or its environment holds a NUL byte or a bad name, which a process cannot receive. Nothing ran.", 126)
        }
        guard let path = executablePath(program, searchPath: env["PATH"]) else {
            return fail("Could not find \(program) on the command's PATH. Nothing ran.", 127)
        }

        var outFDs: [Int32] = [-1, -1], errFDs: [Int32] = [-1, -1]
        guard pipe(&outFDs) == 0 else { return fail("Could not open a pipe for the command. Nothing ran.", 126) }
        guard pipe(&errFDs) == 0 else {
            outFDs.forEach { _ = close($0) }
            return fail("Could not open a pipe for the command. Nothing ran.", 126)
        }
        // Close-on-exec everywhere: the child keeps only the dup2 copies on 1 and 2.
        for fd in outFDs + errFDs { _ = fcntl(fd, F_SETFD, FD_CLOEXEC) }

        func closePipes() { for fd in outFDs + errFDs where fd >= 0 { _ = close(fd) } }
        #if canImport(Darwin)
        var actions: posix_spawn_file_actions_t?
        #else
        var actions = posix_spawn_file_actions_t()
        #endif
        guard posix_spawn_file_actions_init(&actions) == 0 else {
            closePipes()
            return fail("Could not set up the command's output. Nothing ran.", 126)
        }
        defer { posix_spawn_file_actions_destroy(&actions) }
        // If a redirect cannot be set up, the child would write straight to our stdout or stderr, unmasked: run nothing.
        guard posix_spawn_file_actions_adddup2(&actions, outFDs[1], 1) == 0,
              posix_spawn_file_actions_adddup2(&actions, errFDs[1], 2) == 0 else {
            closePipes()
            return fail("Could not set up the command's output. Nothing ran.", 126)
        }

        let argv: [UnsafeMutablePointer<CChar>?] = args.map { strdup($0) } + [nil]
        let envp: [UnsafeMutablePointer<CChar>?] = env.keys.sorted().map { strdup("\($0)=\(env[$0]!)") } + [nil]
        // What execvp does for a file the kernel cannot run (no #! line): hand it to /bin/sh, same arguments and environment.
        let shellArgv: [UnsafeMutablePointer<CChar>?] = (["sh", path] + args.dropFirst()).map { strdup($0) } + [nil]
        defer { (argv + envp + shellArgv).forEach { free($0) } }

        var pid = pid_t()
        var started = posix_spawn(&pid, path, &actions, nil, argv, envp)
        if started == ENOEXEC { started = posix_spawn(&pid, "/bin/sh", &actions, nil, shellArgv, envp) }
        _ = close(outFDs[1]); _ = close(errFDs[1])
        guard started == 0 else {
            _ = close(outFDs[0]); _ = close(errFDs[0])
            return fail("Could not start \(program): \(String(cString: strerror(started))). Nothing ran.", 126)
        }

        let gate = MaskedOutput(secrets: secrets, stdout: stdout, stderr: stderr)
        let done = DispatchGroup()
        for (fd, isError) in [(outFDs[0], false), (errFDs[0], true)] {
            done.enter()
            DispatchQueue.global().async {
                var buffer = [UInt8](repeating: 0, count: 65_536)
                while true {
                    let n = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
                    if n > 0 { gate.feed(Data(buffer[0..<n]), isError: isError); continue }
                    if n < 0 && errno == EINTR { continue }
                    break
                }
                _ = close(fd)
                gate.finish(isError: isError)
                done.leave()
            }
        }
        var status: Int32 = 0
        while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
        done.wait()
        // WIFEXITED / WEXITSTATUS by hand: Swift does not import the macros. A signal gives 128 + its number, as shells do.
        let signal = status & 0x7f
        return signal == 0 ? (status >> 8) & 0xff : 128 + signal
    }

    /// The program as `execvp` would find it on the child's PATH: a name with "/" is used as is.
    private func executablePath(_ program: String, searchPath: String?) -> String? {
        if program.contains("/") { return program }
        for dir in (searchPath ?? "/usr/bin:/bin").split(separator: ":", omittingEmptySubsequences: false) {
            let candidate = (dir.isEmpty ? "." : String(dir)) + "/" + program
            var isDir: ObjCBool = false
            if access(candidate, X_OK) == 0, FileManager.default.fileExists(atPath: candidate, isDirectory: &isDir), !isDir.boolValue { return candidate }
        }
        return nil
    }
}

/// One `SecretMasker` per stream and the two sinks, behind one lock so the sinks are called one at a time.
private final class MaskedOutput: @unchecked Sendable {
    private let lock = NSLock()
    private var maskers: [SecretMasker]
    private let sinks: [(Data) -> Void]

    init(secrets: [String], stdout: @escaping (Data) -> Void, stderr: @escaping (Data) -> Void) {
        maskers = [SecretMasker(secrets: secrets), SecretMasker(secrets: secrets)]
        sinks = [stdout, stderr]
    }

    func feed(_ chunk: Data, isError: Bool) {
        let i = isError ? 1 : 0
        lock.withLock { let ready = maskers[i].feed(chunk); if !ready.isEmpty { sinks[i](ready) } }
    }

    func finish(isError: Bool) {
        let i = isError ? 1 : 0
        lock.withLock { let rest = maskers[i].finish(); if !rest.isEmpty { sinks[i](rest) } }
    }
}
