import Foundation
import CherryCore

extension AppModel {
    private static let sessionCloneRunner = SessionCloneRunner()

    /// Enqueue on the main actor so cleanup always follows an in-flight create.
    private func enqueueSessionClones(_ actions: [SessionCloneAction]) -> Task<SessionCloneRun, Never> {
        let previous = sessionCloneWork
        let runner = Self.sessionCloneRunner
        let work = Task {
            _ = await previous?.value
            return await runner.run(actions)
        }
        sessionCloneWork = work
        return work
    }

    func sweepSessionClonesAtLaunch() {
        guard !sample else { return }
        let runner = Self.sessionCloneRunner
        let support = Self.support
        sessionCloneWork = Task {
            let drafts = await Task.detached { Self.savedCloneSessions(in: support, now: Date()) }.value
            let open = openSessionKeys(drafts: drafts, conversations: [])
            return await runner.run(sessionCloneActions(event: .appLaunched(open: open)))
        }
    }

    // Drafts are stored per board and may not have been loaded by the app's first poll yet.
    private nonisolated static func savedCloneSessions(in support: URL, now: Date) -> [OpenCloneSession] {
        let files = (try? FileManager.default.contentsOfDirectory(at: support, includingPropertiesForKeys: nil)) ?? []
        let draftFiles = files.filter { $0.lastPathComponent.wholeMatch(of: #/feature-drafts-[a-zA-Z0-9]*\.json/#) != nil }
        return draftFiles.flatMap { file -> [OpenCloneSession] in
            guard let data = try? Data(contentsOf: file),
                  var drafts = try? JSONDecoder().decode(FeatureDrafts.self, from: data) else { return [] }
            _ = drafts.archiveStale(now: now)
            return drafts.drafts.values.compactMap(\.cloneSessionAtLaunch)
        }
    }

    func prepareFeatureClones(_ id: String, for kind: CloneKind.SessionKind) async throws {
        try Task.checkCancellation()
        guard !sample, !preparedFeatureClones.contains(id), var draft = featureDraft(id) else { return }

        let repos = sessionCloneRepos(step: step9(draft.project))
        let change: SessionChange = kind == .interview ? .interviewStarted(id, repos) : .plannerStarted(id, repos)
        guard case let .started(startKind, _, _) = sessionCloneEvent(for: change) else { return }
        // The first role owns the folders. The planner reuses the interview's folders even after a restart.
        let key = draft.sessionClones?.key ?? SessionKey(kind: startKind, id: id, repos: repos)
        if draft.sessionClones == nil {
            draft.sessionClones = DraftSessionClones(key: key)
            var next = featureDrafts
            next.save(draft)
            try commitFeatureDrafts(next)
        }

        let work = enqueueSessionClones(sessionCloneActions(event: .started(key.kind, key.id, key.repos)))
        let result = await work.value
        try Task.checkCancellation()
        guard var current = featureDraft(id), current.sessionClones?.key == key, current.cloneSessionAtLaunch?.isOpen == true else {
            throw CancellationError()
        }
        current.sessionClones?.paths = result.paths
        var next = featureDrafts
        next.save(current)
        try commitFeatureDrafts(next)
        preparedFeatureClones.insert(id)
        showSessionCloneMessages(result)
    }

    @discardableResult
    func endFeatureClones(_ change: SessionChange, draft: FeatureDraft?) -> Task<SessionCloneRun, Never>? {
        guard !sample, let key = draft?.sessionClones?.key else { return nil }
        preparedFeatureClones.remove(key.id)
        let actions = sessionCloneEvents(for: change).flatMap { event -> [SessionCloneAction] in
            guard case .ended(let kind, _) = event, kind == key.kind else { return [] }
            return sessionCloneActions(event: event, previousRepos: key.repos)
        }
        return enqueueSessionClones(actions)
    }

    func prepareChatClones(project: String) async -> [SessionClone] {
        if chatCloneWork == nil {
            let id = UUID().uuidString
            let repos = sessionCloneRepos(step: step9(project))
            if let event = sessionCloneEvent(for: .chatOpened(id, repos)) {
                chatCloneKey = SessionKey(kind: .chat, id: id, repos: repos)
                chatCloneWork = enqueueSessionClones(sessionCloneActions(event: event))
            }
        }
        let epoch = chatEpoch
        guard let work = chatCloneWork else { return [] }
        let result = await work.value
        guard epoch == chatEpoch else { return [] }
        if !chatClonesReported {
            showSessionCloneMessages(result)
            chatClonesReported = true
        }
        return result.paths
    }

    func resetChatClones(changingTo project: String?, projectChanged: Bool) {
        guard let key = chatCloneKey else { return }
        let repos = project.map { sessionCloneRepos(step: step9($0)) } ?? []
        let change: SessionChange = projectChanged ? .chatProjectChanged(key.id, repos) : .chatEnded(key.id)
        guard let event = sessionCloneEvent(for: change) else { return }
        let work = enqueueSessionClones(sessionCloneActions(event: event, previousRepos: key.repos))
        chatCloneKey = project.map { _ in SessionKey(kind: .chat, id: key.id, repos: repos) }
        chatCloneWork = project == nil ? nil : work
        chatClonesReported = false
    }

    private func showSessionCloneMessages(_ result: SessionCloneRun) {
        if !result.messages.isEmpty { say(result.messages.joined(separator: "\n")) }
    }
}
