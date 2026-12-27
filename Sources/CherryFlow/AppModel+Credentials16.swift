import CherryCore
import Foundation

// CF-307: the credentials sheet of one project, opened from the project's context menu. The value goes to
// `cherry-flow credentials` (stdin only) through `appCredentialVault()` and never comes back. The rules live in
// Sources/CherryCore/CredentialsScreen.swift; nothing here puts a value in `problems`, a log or a notification.

struct CredentialsState {
    /// The open sheet's screen, or nil when no sheet is open.
    var screen: CredentialsScreen?
    /// An action is running in the helper; the sheet's fields and buttons wait.
    var busy = false
    /// Which opening of the sheet this is: an action finishing after the sheet closed or opened again is dropped.
    var session = UUID()
}

/// Runs credential actions one at a time, across sheets too: an action from a closed sheet finishes before the next
/// sheet's action reads the vault, so two never interleave their reads and index writes.
private actor CredentialsWorker {
    func run(_ start: CredentialsScreen, _ action: @Sendable (inout CredentialsScreen) -> Void) -> CredentialsScreen {
        var s = start
        action(&s)
        return s
    }
}

private let credentialsWorker = CredentialsWorker()

/// CF-308: which credential-waits read is the latest; an older one finishing later is dropped.
@MainActor private var credentialWaitsAsked = 0

extension AppModel {
    /// The sample board has no credentials: the sheet would reach the real Keychain and index.
    var canOpenCredentials: Bool { !sample }

    /// Opens the credentials sheet for `project` and reads its names.
    func openCredentials(project: String) {
        guard canOpenCredentials else { return }
        let home = FileManager.default.homeDirectoryForCurrentUser
        credentials16 = CredentialsState(screen: CredentialsScreen(project: project, vault: appCredentialVault(),
                                                                   index: CredentialIndex(url: credentialIndexURL(home: home))))
        Task { await runCredentials { $0.load() } }
    }

    /// Closes the sheet; the drafts go with it.
    func closeCredentials() {
        credentials16 = CredentialsState()
    }

    /// CF-308: the cards in To Do that wait for a credential name, as access decisions on the Decisions screen. Read again at
    /// each board update and after the sheet saves or deletes. Names only: neither source holds values. No notification.
    /// On CherryAgent its own list is read, so the project is the one its gate looks up, also for a renamed business.
    /// Without CherryAgent (the sample board) the index file is read, with one name per project.
    func refreshCredentialWaits() {
        guard canOpenCredentials else { credentialWaits16 = []; return }
        // A card the board shows out of To Do stops waiting now, whether or not the read below works.
        let toDoIDs = Set(snapshot.tasks.filter { $0.list == .toDo }.map(\.id))
        setCredentialWaits(credentialWaits16.filter { $0.card.map { toDoIDs.contains($0.id) } ?? false })
        credentialWaitsAsked += 1
        let asked = credentialWaitsAsked
        if case .cherry = store {
            Task {
                let r = await Web.load(CherryWriter().credentialsWaiting())
                // An older answer must not replace a newer one; an unreadable one keeps what is shown.
                guard asked == credentialWaitsAsked, r.status == 200, let waiting = credentialWaiting(json: r.data) else { return }
                setCredentialWaits(credentialWaits(tasks: snapshot.tasks, waiting: waiting))
            }
            return
        }
        let toDo = snapshot.tasks.filter { $0.list == .toDo }
        let descs = Dictionary((boardLists.value ?? []).flatMap(\.cards).map { ($0.id, $0.desc) }, uniquingKeysWith: { a, _ in a })
        let index = CredentialIndex(url: credentialIndexURL(home: FileManager.default.homeDirectoryForCurrentUser))
        setCredentialWaits(credentialWaits(tasks: toDo.map { ($0, descs[$0.id] ?? "") }, index: index))
    }

    private func setCredentialWaits(_ waits: [Decision]) { if waits != credentialWaits16 { credentialWaits16 = waits } }

    func saveNewCredential() async { await runCredentials { $0.add() } }
    func replaceCredential(_ name: String) async { await runCredentials { $0.replace(name: name) } }
    func deleteCredential(_ name: String) async { await runCredentials { $0.delete(name: name) } }

    /// Runs one action off the main thread on the worker, since the helper may wait on the Keychain. The value draft is emptied on
    /// screen at once, so it does not stay in the field while the helper runs.
    private func runCredentials(_ action: @escaping @Sendable (inout CredentialsScreen) -> Void) async {
        guard let start = credentials16.screen, !credentials16.busy else { return }
        let session = credentials16.session
        credentials16.busy = true
        credentials16.screen?.draftValue = ""
        let done = await credentialsWorker.run(start, action)
        refreshCredentialWaits() // CF-308: a save or delete changed the index, open sheet or not
        // The sheet may have been closed, or opened again, while the helper ran: that sheet's state is not this one's.
        guard credentials16.session == session, credentials16.screen != nil else { return }
        credentials16.screen = done
        credentials16.busy = false
    }
}
