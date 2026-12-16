import Foundation
import CherryCore

// `cherry-flow credentials set|delete|names`: the app's way into the Keychain. The value comes only on stdin, and no
// output ever holds it. Machine-read by CLICredentialVault, so messages stay English.

let credentialsUsage = """
usage: cherry-flow credentials set PROJECT NAME   (the value is read from stdin; one final newline is dropped)
       cherry-flow credentials delete PROJECT NAME
       cherry-flow credentials names PROJECT
"""

/// Runs `cherry-flow credentials`. Exit codes: 0 ok, 2 wrong use or invalid name, 3 not found, 4 the Keychain failed
/// (the output names the status).
public func runCredentialsCommand(_ args: [String], stdin: Data, vault: CredentialVault) -> (code: Int32, output: String) {
    guard args.first == "credentials", args.count >= 3, !args[2].isEmpty else { return (2, credentialsUsage) }
    let project = args[2]
    func keychainFailed(_ error: Error) -> (code: Int32, output: String) {
        switch error {
        case CredentialVaultError.failed(let status): return (4, "The Keychain failed with status \(status).")
        case CredentialVaultError.invalidName(let name): return (2, "\(name) is not a valid credential name.")
        default: return (4, "The Keychain failed with status \(credentialCLIBrokenStatus).")
        }
    }
    switch (args[1], args.count) {
    case ("names", 3):
        do { return (0, try vault.names(project: project).joined(separator: "\n")) } catch { return keychainFailed(error) }
    case ("set", 4), ("delete", 4):
        let name = args[3]
        if let problem = credentialNameProblem(name) { return (2, "\(name) is not a valid credential name: \(problem)") }
        if args[1] == "delete" {
            do {
                guard try vault.names(project: project).contains(name) else { return (3, "No credential \(name) in \(project).") }
                try vault.delete(project: project, name: name)
                return (0, "Deleted \(name) from \(project).")
            } catch { return keychainFailed(error) }
        }
        // Scalar for scalar, a leading U+FEFF included, as the Keychain vault reads it back.
        guard var value = String(validating: stdin, as: UTF8.self) else { return (2, "The value on stdin is not UTF-8. Nothing was saved.") }
        // Only one final newline goes: `echo` adds it. Inner spaces and line breaks are part of the value.
        if value.unicodeScalars.last == "\n" { value.unicodeScalars.removeLast() }
        do {
            try vault.save(project: project, name: name, value: value)
            return (0, "Saved \(name) in \(project).")
        } catch { return keychainFailed(error) }
    default:
        return (2, credentialsUsage)
    }
}
