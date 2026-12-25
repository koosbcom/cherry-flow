import Foundation

// Why a card in To Do does not start: the unfinished cards on its `Depends on:` line, and the card at the end of that chain that
// really holds it. A parked card (Backlog or Discarded) never moves by itself, so everything behind it waits for good.

/// What holds a To Do card back.
public struct CardWait: Equatable, Sendable {
    /// The unfinished cards on its own `Depends on:` line, in that order.
    public var on: [TaskItem]
    /// The cards at the end of the chain, where a fix has to happen.
    public var roots: [TaskItem]
    /// The first root nothing will move by itself.
    public var parked: TaskItem? { roots.first(where: isParked) }
}

private func isParked(_ t: TaskItem) -> Bool { t.list == .backlog || t.list == .discarded }

extension TaskItem {
    /// How a person names the card: its CF id, or the short link of a Trello card.
    var reference: String { id.uppercased().hasPrefix("CF-") || shortLink.isEmpty ? id : shortLink }
}

/// Finds what each card waits for. Built once per board, so a big board is indexed once.
public struct CardWaits: Sendable {
    private let byReference: [String: TaskItem]

    public init(_ tasks: [TaskItem]) {
        byReference = Dictionary(tasks.flatMap { t in Set([t.id, t.shortLink]).filter { !$0.isEmpty }.map { ($0, t) } }, uniquingKeysWith: { a, _ in a })
    }

    /// Nil when the card is not in To Do or nothing holds it. A reference that is not among the tasks counts as finished: the
    /// snapshot leaves out older Done cards, and `stuckReason` already reports one that does not exist.
    public func wait(for task: TaskItem) -> CardWait? {
        guard task.list == .toDo else { return nil }
        let on = unfinished(task)
        guard !on.isEmpty else { return nil }
        var roots: [TaskItem] = [], seen: Set<String> = [task.id]
        func walk(_ t: TaskItem) {
            guard seen.insert(t.id).inserted else { return }
            let next = t.list == .toDo ? unfinished(t) : []
            if next.isEmpty { roots.append(t) } else { next.forEach(walk) }
        }
        on.forEach(walk)
        return CardWait(on: on, roots: roots)
    }

    private func unfinished(_ task: TaskItem) -> [TaskItem] {
        task.dependsOn.compactMap { byReference[$0] }.filter { $0.id != task.id && $0.list != .done && $0.phase != .done }
    }
}

/// The board with each waiting card saying what it waits for, instead of "Getting ready". Behind a parked card it counts as stuck.
func withWaits(_ tasks: [TaskItem]) -> [TaskItem] {
    let waits = CardWaits(tasks)
    return tasks.map { t in
        // A failed preparation still counts as stuck, but the Board keeps naming the card it waits for.
        guard t.stuck == nil || t.stuck == t.groomFailure, let wait = waits.wait(for: t) else { return t }
        var t = t
        if let parked = wait.parked {
            t.stuck = coreText("Blocked by %@, which is in %@", table: "Shell", parked.reference, parked.list.title)
        } else if t.phase == nil || t.groomFailure != nil, t.status != notPickedUp, let first = wait.on.first {
            t.status = coreText("Waiting for %@", table: "Shell", first.reference)
        }
        return t
    }
}
