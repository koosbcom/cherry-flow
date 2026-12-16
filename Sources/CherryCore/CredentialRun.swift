import Foundation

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
    let known: [String: [String]]
    do { known = try index.load() } catch {
        return .refuse(code: 4, message: "Could not read the credential names index. Nothing ran.")
    }
    switch credentialGrant(project: project, list: list, desc: card, vault: vault) {
    case .granted(let values):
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

/// The real spawner: `Process`, one `Pipe` and one `SecretMasker` per output stream, stdin inherited.
public struct ProcessMaskedSpawner: MaskedSpawner {
    public init() {}

    public func spawn(_ args: [String], env: [String: String], secrets: [String], stdout: @escaping (Data) -> Void, stderr: @escaping (Data) -> Void) -> Int32 {
        guard !args.isEmpty else { return 2 }
        let process = Process()
        // env looks the program up on the child's own PATH, so the parent's PATH never decides what runs.
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["--"] + args
        process.environment = env
        let out = Pipe(), err = Pipe()
        process.standardOutput = out
        process.standardError = err
        let gate = MaskedOutput(secrets: secrets, stdout: stdout, stderr: stderr)
        let done = DispatchGroup()
        for (pipe, isError) in [(out, false), (err, true)] {
            done.enter()
            pipe.fileHandleForReading.readabilityHandler = { handle in
                let chunk = handle.availableData
                if chunk.isEmpty {
                    handle.readabilityHandler = nil
                    gate.finish(isError: isError)
                    done.leave()
                } else {
                    gate.feed(chunk, isError: isError)
                }
            }
        }
        do {
            try process.run()
        } catch {
            for pipe in [out, err] { pipe.fileHandleForReading.readabilityHandler = nil }
            let message = SecretMasker.mask("Could not start \(args[0]): \(error.localizedDescription)\n", secrets: secrets)
            stderr(Data(message.utf8))
            return 127
        }
        // Our copies of the write ends must close, or the readers never see the end of the stream.
        try? out.fileHandleForWriting.close()
        try? err.fileHandleForWriting.close()
        process.waitUntilExit()
        done.wait()
        return process.terminationStatus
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
