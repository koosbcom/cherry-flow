import Foundation

// CF-308: a card in To Do whose `Needs access:` names a credential its project has not saved waits there (CF-304). The
// dispatcher only knows the aws profile and Keychain forms, so this decision comes from Cherry Flow. Names only, never values.

/// One access decision per card in To Do that asks for names `index` does not hold for its project, in board order.
public func credentialWaits(tasks: [(task: TaskItem, desc: String)], index: [String: [String]]) -> [Decision] {
    tasks.compactMap { task, desc in
        guard task.list == .toDo else { return nil }
        let saved = Set(index[task.project] ?? [])
        let missing = credentialNeeds(desc: desc).filter { !saved.contains($0) }
        guard !missing.isEmpty else { return nil }
        let names = missing.joined(separator: ", ")
        let open = keyed {
            DecisionOption(label: coreText("Open credentials", table: "Decisions"),
                           detail: coreText("Save the missing names for %@. The card starts once they are saved.", table: "Decisions", task.project),
                           action: .openCredentials(project: task.project))
        }
        var d = Decision(kind: .access, question: coreText("This card waits for a credential", table: "Decisions"),
                         reason: coreText("It needs %@, which %@ has not saved yet. It stays in To Do until then.", table: "Decisions", names, task.project),
                         recommended: open, alternatives: [.openCard])
        d.card = task
        return d
    }
}

/// Like `credentialWaits(tasks:index:)`, reading the names index file. An index that can't be read counts as empty, as
/// the store's gate does: the card waits, so the decision shows.
public func credentialWaits(tasks: [(task: TaskItem, desc: String)], index: CredentialIndex) -> [Decision] {
    credentialWaits(tasks: tasks, index: (try? index.load()) ?? [:])
}
