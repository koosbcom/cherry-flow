import Foundation

// CF-308: a card in To Do whose `Needs access:` names a credential its project has not saved waits there (CF-304). The
// dispatcher only knows the aws profile and Keychain forms, so this decision comes from Cherry Flow. Names only, never values.

/// One card that waits for credential names. `project` is the name the gate looks the index up by: on CherryAgent, the
/// project as stored, which stays the same when the app shows a renamed business under its new name.
public struct CredentialWait: Equatable, Sendable {
    public var card: String
    public var project: String
    public var names: [String]
    public init(card: String, project: String, names: [String]) { self.card = card; self.project = project; self.names = names }
}

/// CherryAgent's `GET /agent/credentials/waiting`: the cards it keeps in To Do, with their stored project. Nil when unreadable.
public func credentialWaiting(json: Data) -> [CredentialWait]? {
    guard let rows = (try? JSONSerialization.jsonObject(with: json)) as? [[String: Any]] else { return nil }
    return rows.compactMap { r in
        guard let card = r["card"] as? String, let project = r["project"] as? String, let names = r["names"] as? [String], !names.isEmpty else { return nil }
        return CredentialWait(card: card, project: project, names: names)
    }
}

/// One access decision per card in To Do that `waiting` names, in board order. The button opens the credentials of the
/// project the wait names, so a save lands where the gate reads it.
public func credentialWaits(tasks: [TaskItem], waiting: [CredentialWait]) -> [Decision] {
    tasks.compactMap { task in
        guard task.list == .toDo, let wait = waiting.first(where: { $0.card == task.id || $0.card == task.shortLink }) else { return nil }
        let open = keyed {
            DecisionOption(label: coreText("Open credentials", table: "Decisions"),
                           detail: coreText("Saving the missing names lifts the card's wait for a credential.", table: "Decisions"),
                           action: .openCredentials(project: wait.project))
        }
        var d = Decision(kind: .access, question: coreText("This card waits for a credential", table: "Decisions"),
                         reason: coreText("It needs %@, not saved for this project yet. Until then it stays in To Do.", table: "Decisions", wait.names.joined(separator: ", ")),
                         recommended: open, alternatives: [.openCard])
        d.card = task
        return d
    }
}

/// From the names index, for a board CherryAgent does not keep (Trello), where a project has one name only.
public func credentialWaits(tasks: [(task: TaskItem, desc: String)], index: [String: [String]]) -> [Decision] {
    let waiting = tasks.compactMap { task, desc -> CredentialWait? in
        guard task.list == .toDo else { return nil }
        let saved = Set(index[task.project] ?? [])
        let missing = credentialNeeds(desc: desc).filter { !saved.contains($0) }
        return missing.isEmpty ? nil : CredentialWait(card: task.id, project: task.project, names: missing)
    }
    return credentialWaits(tasks: tasks.map(\.task), waiting: waiting)
}

/// Like `credentialWaits(tasks:index:)`, reading the names index file. An index that can't be read counts as empty, as
/// the store's gate does: the card waits, so the decision shows.
public func credentialWaits(tasks: [(task: TaskItem, desc: String)], index: CredentialIndex) -> [Decision] {
    credentialWaits(tasks: tasks, index: (try? index.load()) ?? [:])
}
