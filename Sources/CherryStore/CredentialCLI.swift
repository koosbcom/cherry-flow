import Foundation
import CherryCore
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

// `cherry-flow credentials set|delete|names`: the app's way into the Keychain. The value comes only on stdin, and no
// output ever holds it. Machine-read by CLICredentialVault, so messages stay English.

let credentialsUsage = """
usage: cherry-flow credentials set PROJECT NAME   (the value is read from stdin; one final newline is dropped)
       cherry-flow credentials delete PROJECT NAME
       cherry-flow credentials names PROJECT
"""

/// Why `args` is wrong use (code 2 and the message), or nil when they are fine. `main` asks before it reads stdin, so a
/// wrong call never waits for input.
public func credentialsUsageProblem(_ args: [String]) -> (code: Int32, output: String)? {
    guard args.first == "credentials", args.count >= 3, !args[2].isEmpty else { return (2, credentialsUsage) }
    switch (args[1], args.count) {
    case ("names", 3): return nil
    case ("set", 4), ("delete", 4):
        let name = args[3]
        if let problem = credentialNameProblem(name) { return (2, "\(name) is not a valid credential name: \(problem)") }
        return nil
    default: return (2, credentialsUsage)
    }
}

/// Runs `cherry-flow credentials`. Exit codes: 0 ok, 2 wrong use or invalid name, 3 not found, 4 the Keychain failed
/// (the output names the status). `set` and `delete` hold one lock across invocations, so of two deletes of one item
/// exactly one returns 0 and the other 3.
public func runCredentialsCommand(_ args: [String], stdin: Data, vault: CredentialVault) -> (code: Int32, output: String) {
    runCredentialsCommand(args, stdin: stdin, vault: vault, lockPath: credentialsLockPath())
}

func runCredentialsCommand(_ args: [String], stdin: Data, vault: CredentialVault, lockPath: String) -> (code: Int32, output: String) {
    if let problem = credentialsUsageProblem(args) { return problem }
    let project = args[2]
    func keychainFailed(_ error: Error) -> (code: Int32, output: String) {
        switch error {
        case CredentialVaultError.failed(let status): return (4, "The Keychain failed with status \(status).")
        case CredentialVaultError.invalidName(let name): return (2, "\(name) is not a valid credential name.")
        default: return (4, "The Keychain failed with status \(credentialCLIBrokenStatus).")
        }
    }
    if args[1] == "names" {
        do { return (0, try vault.names(project: project).joined(separator: "\n")) } catch { return keychainFailed(error) }
    }
    let name = args[3]
    if args[1] == "delete" {
        do {
            return try withCredentialsLock(lockPath) {
                guard try vault.names(project: project).contains(name) else { return (3, "No credential \(name) in \(project).") }
                try vault.delete(project: project, name: name)
                return (0, "Deleted \(name) from \(project).")
            }
        } catch { return keychainFailed(error) }
    }
    // Scalar for scalar, a leading U+FEFF included, as the Keychain vault reads it back.
    guard var value = String(validating: stdin, as: UTF8.self) else { return (2, "The value on stdin is not UTF-8. Nothing was saved.") }
    // Only one final newline goes: `echo` adds it. Inner spaces and line breaks are part of the value.
    if value.unicodeScalars.last == "\n" { value.unicodeScalars.removeLast() }
    do {
        try withCredentialsLock(lockPath) { try vault.save(project: project, name: name, value: value) }
        return (0, "Saved \(name) in \(project).")
    } catch { return keychainFailed(error) }
}

/// errSecIO, the status for a lock file that cannot be opened or taken.
private let credentialsLockStatus: Int32 = -36

/// The per-user temporary folder from the system, not from TMPDIR, so every invocation of the user shares one lock.
private func credentialsLockPath() -> String {
    var dir = NSTemporaryDirectory()
    #if canImport(Darwin)
    var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
    if confstr(_CS_DARWIN_USER_TEMP_DIR, &buffer, buffer.count) > 0 {
        let path = String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        if !path.isEmpty { dir = path }
    }
    #endif
    return (dir.hasSuffix("/") ? String(dir.dropLast()) : dir) + "/cherry-flow-credentials-cli.lock"
}

/// Holds an exclusive `flock` on `path` around `body`, across threads and processes.
func withCredentialsLock<T>(_ path: String, _ body: () throws -> T) throws -> T {
    let fd = open(path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw CredentialVaultError.failed(status: credentialsLockStatus) }
    defer { close(fd) }
    while flock(fd, LOCK_EX) != 0 {
        if errno != EINTR { throw CredentialVaultError.failed(status: credentialsLockStatus) }
    }
    return try body()
}
