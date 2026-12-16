import Foundation

// The app's CredentialVault. The app never touches the Keychain: it calls `cherry-flow credentials …`, the CLI that owns
// it (AGENTS.md "Credentials Keychain"). The value goes on stdin only, never in argv.

/// errSecInteractionNotAllowed: the app may not read values; only `cherry-flow run` does.
public let credentialAppLookupStatus: Int32 = -25308
/// errSecInternalComponent: the CLI ended in a way that carried no Keychain status (it could not start, or crashed).
public let credentialCLIBrokenStatus: Int32 = -2070

public struct CLICredentialVault: CredentialVault {
    public let binary: URL
    public let runner: InputCommandRunner

    public init(binary: URL, runner: InputCommandRunner) {
        self.binary = binary; self.runner = runner
    }

    private func call(_ args: [String], input: Data = Data()) -> CommandResult {
        runner.run([binary.path, "credentials"] + args, input: input, in: binary.deletingLastPathComponent())
    }

    /// The error for a failed run, with the Keychain status the CLI printed. The output never holds a value.
    private func failure(_ r: CommandResult, name: String?) -> CredentialVaultError {
        if r.status == 2, let name { return .invalidName(name) }
        let text = r.out + "\n" + r.err
        if r.status == 4, let m = text.firstMatch(of: /status (-?[0-9]+)/), let status = Int32(m.1) { return .failed(status: status) }
        return .failed(status: credentialCLIBrokenStatus)
    }

    public func names(project: String) throws -> [String] {
        let r = call(["names", project])
        guard r.status == 0 else { throw failure(r, name: nil) }
        return r.out.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
    }

    public func lookup(project: String, name: String) -> CredentialLookup { .failed(status: credentialAppLookupStatus) }

    public func save(project: String, name: String, value: String) throws {
        if credentialNameProblem(name) != nil { throw CredentialVaultError.invalidName(name) }
        // The CLI drops one final "\n" from stdin (what `echo` adds), so the app adds one: the value saved is exact.
        let r = call(["set", project, name], input: Data((value + "\n").utf8))
        guard r.status == 0 else { throw failure(r, name: name) }
    }

    /// Code 3 (nothing saved under that name) is not an error: the credential is gone either way.
    public func delete(project: String, name: String) throws {
        if credentialNameProblem(name) != nil { throw CredentialVaultError.invalidName(name) }
        let r = call(["delete", project, name])
        guard r.status == 0 || r.status == 3 else { throw failure(r, name: name) }
    }
}

#if os(macOS) || os(Linux)
/// The app's vault: the `cherry-flow` helper inside the app bundle, run with stdin.
public func appCredentialVault() -> CredentialVault {
    let binary = Bundle.main.url(forAuxiliaryExecutable: "cherry-flow")
        ?? Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/cherry-flow")
    return CLICredentialVault(binary: binary, runner: ProcessInputRunner())
}
#endif
