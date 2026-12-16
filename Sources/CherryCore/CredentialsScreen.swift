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

    /// Saves a new name with the draft value. A name the vault already holds is refused: use `replace(name:)`. The vault's
    /// own names are read first, so a list that is out of date (or shown from the index after a failure) never overwrites.
    public mutating func add() {
        defer { draftValue = "" }
        let name = draftName.trimmingCharacters(in: .whitespaces)
        if let why = credentialNameProblem(name) { problem = why; return }
        guard !draftValue.isEmpty else { problem = coreText("Type a value to save.", table: "Credentials"); return }
        guard let saved = currentNames() else { return }
        if saved.contains(name) {
            rows = saved
            problem = coreText("%@ is already saved. Use Replace value… to change it.", table: "Credentials", name)
            return
        }
        do {
            try vault.save(project: project, name: name, value: draftValue)
        } catch {
            fail(error)
            return
        }
        draftName = ""
        refresh(after: saved + [name])
    }

    /// Gives a name the vault still holds the draft value. A name deleted since the list was read is not made again.
    public mutating func replace(name: String) {
        defer { draftValue = "" }
        if let why = credentialNameProblem(name) { problem = why; return }
        guard !draftValue.isEmpty else { problem = coreText("Type a value to save.", table: "Credentials"); return }
        guard let saved = currentNames() else { return }
        guard saved.contains(name) else {
            rows = saved
            saveIndex()
            problem = coreText("%@ is no longer saved. Add it again to give it a value.", table: "Credentials", name)
            return
        }
        do {
            try vault.save(project: project, name: name, value: draftValue)
        } catch {
            fail(error)
            return
        }
        refresh(after: saved)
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
        refresh(after: rows.filter { $0 != name })
    }

    /// The vault's names for the project, sorted. Nil when the vault failed: the problem says so and nothing is written.
    private mutating func currentNames() -> [String]? {
        do {
            return try vault.names(project: project).sorted()
        } catch {
            fail(error)
            return nil
        }
    }

    /// After a change the vault took: the list and the index come from the vault's names again, so names saved
    /// elsewhere meanwhile are kept. When that read fails, the list shows `expected` and the index is left as it was.
    private mutating func refresh(after expected: [String]) {
        do {
            rows = try vault.names(project: project).sorted()
        } catch CredentialVaultError.failed(let status) {
            rows = Set(expected).sorted()
            keychainFailed = true
            problem = coreText("Saved, but the Keychain failed reading the names again (status %@). Open the sheet again to refresh.", table: "Credentials", String(status))
            return
        } catch {
            rows = Set(expected).sorted()
            fail(error)
            return
        }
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
