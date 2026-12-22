import Foundation

public enum SessionChange: Sendable {
    case interviewStarted(String, [String])
    case plannerStarted(String, [String])
    case planBecameCards(String)
    case draftDiscarded(String)
    case chatOpened(String, [String])
    case chatEnded(String)
    case chatProjectChanged(String, [String])
    case chatPanelClosed
}

public func sessionCloneEvent(for change: SessionChange) -> SessionCloneEvent? {
    switch change {
    case .interviewStarted(let id, let repos): .started(.interview, id, repos)
    case .plannerStarted(let id, let repos): .started(.planner, id, repos)
    case .planBecameCards(let id), .draftDiscarded(let id): .ended(.planner, id)
    case .chatOpened(let id, let repos): .started(.chat, id, repos)
    case .chatEnded(let id): .ended(.chat, id)
    case .chatProjectChanged(let id, let repos): .projectChanged(.chat, id, repos)
    case .chatPanelClosed: nil
    }
}

public func sessionCloneEvents(for change: SessionChange) -> [SessionCloneEvent] {
    guard let event = sessionCloneEvent(for: change) else { return [] }
    switch change {
    case .planBecameCards(let id), .draftDiscarded(let id): return [event, .ended(.interview, id)]
    default: return [event]
    }
}

public struct OpenCloneSession: Sendable {
    public let key: SessionKey
    public let isOpen: Bool

    public init(key: SessionKey, isOpen: Bool) {
        self.key = key
        self.isOpen = isOpen
    }
}

public func openSessionKeys(drafts: [OpenCloneSession], conversations: [OpenCloneSession]) -> [SessionKey] {
    (drafts + conversations).filter(\.isOpen).map(\.key)
}

public struct DraftSessionClones: Codable, Equatable, Sendable {
    public let key: SessionKey
    public var paths: [SessionClone]

    public init(key: SessionKey, paths: [SessionClone] = []) {
        self.key = key
        self.paths = paths
    }
}

extension FeatureDraft {
    public var cloneSessionAtLaunch: OpenCloneSession? {
        sessionClones.map { OpenCloneSession(key: $0.key, isOpen: archivedAt == nil && phase != .created) }
    }
}
