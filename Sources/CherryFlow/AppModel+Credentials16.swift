import CherryCore
import Foundation

// CF-307: the credentials sheet of one project, opened from the project's context menu. The value goes to
// `cherry-flow credentials` (stdin only) through `appCredentialVault()` and never comes back. The rules live in
// Sources/CherryCore/CredentialsScreen.swift; nothing here puts a value in `problems`, a log or a notification.

struct CredentialsState {
    /// The open sheet's screen, or nil when no sheet is open.
    var screen: CredentialsScreen?
    /// An action is running in the helper; the sheet's buttons wait.
    var busy = false
}

extension AppModel {
    /// Opens the credentials sheet for `project` and reads its names.
    func openCredentials(project: String) {
        let home = FileManager.default.homeDirectoryForCurrentUser
        credentials16 = CredentialsState(screen: CredentialsScreen(project: project, vault: appCredentialVault(),
                                                                   index: CredentialIndex(url: credentialIndexURL(home: home))))
        Task { await runCredentials { $0.load() } }
    }

    /// Closes the sheet; the drafts go with it.
    func closeCredentials() {
        credentials16 = CredentialsState()
    }

    func saveNewCredential() async { await runCredentials { $0.add() } }
    func replaceCredential(_ name: String) async { await runCredentials { $0.replace(name: name) } }
    func deleteCredential(_ name: String) async { await runCredentials { $0.delete(name: name) } }

    /// Runs one action off the main thread, since the helper may wait on the Keychain. The value draft is emptied on
    /// screen at once, so it does not stay in the field while the helper runs.
    private func runCredentials(_ action: @escaping @Sendable (inout CredentialsScreen) -> Void) async {
        guard let start = credentials16.screen, !credentials16.busy else { return }
        credentials16.busy = true
        credentials16.screen?.draftValue = ""
        let done = await Task.detached { var s = start; action(&s); return s }.value
        // The sheet may have been closed, or opened for another project, while the helper ran.
        guard credentials16.busy, credentials16.screen?.project == done.project else { return }
        credentials16.screen = done
        credentials16.busy = false
    }
}
