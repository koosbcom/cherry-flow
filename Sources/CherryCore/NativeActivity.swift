import Foundation

public struct NativeSessionActivity: Codable, Equatable, Sendable {
    public let id: String
    public let state: String
    public let lastEventAt: String

    public init(id: String, state: String, lastEventAt: String) {
        self.id = id
        self.state = state
        self.lastEventAt = lastEventAt
    }
}

public func nativeActivity(_ sessions: [NativeSessionActivity]) -> T3Activity {
    T3Activity(sessions.compactMap { session in
        guard let at = isoDate(session.lastEventAt) else { return nil }
        return T3Thread(id: session.id, updatedAt: at, active: session.state == "running" || session.state == "waiting")
    })
}

public func mergedActivity(t3: T3Activity?, native: T3Activity) -> T3Activity {
    var activity = t3 ?? T3Activity()
    for (id, thread) in native.threads where id.hasPrefix("cf-") || activity.threads[id] == nil {
        activity.threads[id] = thread
    }
    return activity
}

/// The board lists exclude cards that may still have an old dispatcher state after a move.
public func t3Needed(dispatcher: DispatcherData, lists: [TrelloList]? = nil) -> Bool {
    if let lists {
        return lists.contains { list in
            guard let kind = ListKind(listName: list.name), ![.done, .discarded, .backlog].contains(kind) else { return false }
            return list.cards.contains { card in dispatcher.cards[card.id].map(hasLegacyThread) ?? false }
        }
    }
    return dispatcher.cards.values.contains(where: hasLegacyThread)
}

private func hasLegacyThread(_ state: CardState) -> Bool {
    func legacy(_ id: String?) -> Bool { id.map { !$0.isEmpty && !$0.hasPrefix("cf-") } ?? false }
    switch state.phase {
    case .building, .approval: return legacy(state.builder)
    case .verifying: return legacy(state.verifier)
    case .deciding: return legacy(state.decider)
    case .asking:
        switch state.resumeTo {
        case "starting": return false
        case "verifying": return legacy(state.verifier)
        case "deciding": return legacy(state.decider) || legacy(state.verifier)
        default: return legacy(state.builder) || legacy(state.verifier)
        }
    default: return false
    }
}

public func nativeVerdict(lastJSON: Data) -> String? {
    struct Last: Decodable {
        let type: String
        let text: String?
        let json: String?
    }
    struct Turn: Decodable { let isError: Bool }

    guard let last = try? JSONDecoder().decode(Last.self, from: lastJSON), let text = last.text else { return nil }
    if last.type == "turnEnded" {
        guard let json = last.json, (try? JSONDecoder().decode(Turn.self, from: Data(json.utf8)))?.isError == false else { return nil }
    } else if last.type != "text" {
        return nil
    }
    return failedVerdictText(text)
}
