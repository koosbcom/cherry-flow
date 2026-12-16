import Foundation

// CF-307: one project's credentials screen. It lists names only; a value goes from the draft to the vault and never
// comes back. Every action empties the value draft, failures included, and no message or printout carries a value.

public struct CredentialsScreen: Sendable {
    public let project: String
    /// The project's credential names, sorted. Never values.
    public private(set) var rows: [String] = []
    public var draftName = ""
    /// The value being typed. Emptied after every action; never printed (see the description below).
    public var draftValue = ""
    /// What went wrong with the last action, for the screen. Never holds a value.
    public private(set) var problem: String?
    /// True when the vault itself failed (for example -25293), as opposed to a name that is simply not saved.
    public private(set) var keychainFailed = false

    private let vault: any CredentialVault
    private let index: CredentialIndex

    /// In the app `vault` is `appCredentialVault()` and `index` is at `credentialIndexURL(home:)`.
    public init(project: String, vault: any CredentialVault, index: CredentialIndex) {
        self.project = project
        self.vault = vault
        self.index = index
    }

    /// Reads the names from the vault and brings the index in line. When the vault fails, the list shows the index's
    /// names and the error, and the index is left as it was: a broken Keychain is not "nothing saved".
    public mutating func load() {
        defer { draftValue = "" }
        do {
            let names = try vault.names(project: project).sorted()
            rows = names
            problem = nil
            keychainFailed = false
            saveIndex()
        } catch {
            rows = (try? index.names(project: project)) ?? rows
            fail(error)
        }
    }

    /// Saves a new name with the draft value. A name already saved is refused: use `replace(name:)`.
    public mutating func add() {
        defer { draftValue = "" }
        let name = draftName.trimmingCharacters(in: .whitespaces)
        if let why = credentialNameProblem(name) { problem = why; return }
        if rows.contains(name) {
            problem = coreText("%@ is already saved. Use Replace value… to change it.", table: "Credentials", name)
            return
        }
        guard !draftValue.isEmpty else { problem = coreText("Type a value to save.", table: "Credentials"); return }
        do {
            try vault.save(project: project, name: name, value: draftValue)
        } catch {
            fail(error)
            return
        }
        rows = (rows + [name]).sorted()
        draftName = ""
        problem = nil
        keychainFailed = false
        saveIndex()
    }

    /// Gives a saved name the draft value. The list stays the same.
    public mutating func replace(name: String) {
        defer { draftValue = "" }
        if let why = credentialNameProblem(name) { problem = why; return }
        guard !draftValue.isEmpty else { problem = coreText("Type a value to save.", table: "Credentials"); return }
        do {
            try vault.save(project: project, name: name, value: draftValue)
        } catch {
            fail(error)
            return
        }
        if !rows.contains(name) { rows = (rows + [name]).sorted() }
        problem = nil
        keychainFailed = false
        saveIndex()
    }

    /// Removes the name from the vault, the list and the index.
    public mutating func delete(name: String) {
        defer { draftValue = "" }
        if let why = credentialNameProblem(name) { problem = why; return }
        do {
            try vault.delete(project: project, name: name)
        } catch {
            fail(error)
            return
        }
        rows.removeAll { $0 == name }
        problem = nil
        keychainFailed = false
        saveIndex()
    }

    /// Clears the message, for when the screen is shown again.
    public mutating func clearProblem() { problem = nil }

    private mutating func fail(_ error: Error) {
        switch error {
        case CredentialVaultError.failed(let status):
            keychainFailed = true
            problem = coreText("The Keychain failed (status %@). Nothing was changed.", table: "Credentials", String(status))
        case CredentialVaultError.invalidName(let bad):
            problem = credentialNameProblem(bad) ?? coreText("Use 1 to 64 capital letters, digits or underscores, starting with a letter.", table: "Credentials")
        default:
            // Any other error is a type name and a code, never the value: the vault never puts it in an error.
            problem = coreText("The credential could not be changed: %@", table: "Credentials", String(describing: type(of: error)))
        }
    }

    /// Writes the list to the index. The vault already changed, so a failure here is reported but nothing is undone.
    private mutating func saveIndex() {
        do {
            try index.save(project: project, names: rows)
        } catch {
            problem = coreText("Saved, but the names list could not be updated.", table: "Credentials")
        }
    }
}

/// What prints the screen: the project, the names and the problem. The value draft only shows as typed or empty.
extension CredentialsScreen: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var description: String {
        "CredentialsScreen(project: \(project), rows: \(rows), draftName: \(draftName), draftValue: \(draftValue.isEmpty ? "empty" : "hidden"), problem: \(problem ?? "none"))"
    }

    public var debugDescription: String { description }

    public var customMirror: Mirror {
        Mirror(self, children: [
            "project": project, "rows": rows, "draftName": draftName,
            "draftValue": draftValue.isEmpty ? "empty" : "hidden", "problem": problem ?? "none",
        ], displayStyle: .struct)
    }
}
