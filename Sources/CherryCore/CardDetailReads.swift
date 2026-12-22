import Foundation

/// Coordinates comment reads independently of SwiftUI's view lifecycle.
@MainActor
public final class CardDetailReads {
    public typealias Completion = @MainActor (Bool) -> Void

    private struct Read {
        let generation = UUID()
        var callbacks: [Completion] = []
        var posted: [TrelloComment] = []
    }

    private var reads: [CardRelationsDraftKey: Read] = [:]

    public init() {}

    /// Ordinary callers share work. A new panel opening can replace a read and inherit its waiters.
    @discardableResult
    public func request(
        _ key: CardRelationsDraftKey, reopening: Bool = false, after: Completion? = nil,
        load: @escaping @MainActor () async -> [TrelloComment]?,
        publish: @escaping @MainActor ([TrelloComment]?) -> Bool
    ) -> Task<Void, Never>? {
        if !reopening, reads[key] != nil {
            if let after { reads[key]?.callbacks.append(after) }
            return nil
        }
        var read = Read(callbacks: reads[key]?.callbacks ?? [], posted: reads[key]?.posted ?? [])
        if let after { read.callbacks.append(after) }
        let generation = read.generation
        reads[key] = read
        return Task {
            let found = await load()
            guard let current = reads[key], current.generation == generation else { return }
            reads[key] = nil
            let accepted = publish(found.map { merging($0, posted: current.posted) })
            for callback in current.callbacks { callback(accepted) }
        }
    }

    public func notePosted(_ comment: TrelloComment, for key: CardRelationsDraftKey) {
        reads[key]?.posted.append(comment)
    }

    public func reset() {
        let pending = reads
        reads.removeAll()
        for read in pending.values {
            for callback in read.callbacks { callback(false) }
        }
    }

    private func merging(_ found: [TrelloComment], posted: [TrelloComment]) -> [TrelloComment] {
        posted.reversed().filter { local in
            !found.contains { remote in
                if let id = local.id { return id == remote.id }
                return local == remote
            }
        } + found
    }
}
