import Foundation
import Observation
import CherryCore

struct AgentChatContext: Equatable, Sendable {
    let socket: String
    let card: String
    let role: ModelRole
    let thread: String?
    let showsQuota: Bool
    let chains: [ModelRole: [ModelPick]]
}

extension AppModel {
    func agentChatContext(for task: TaskItem) -> AgentChatContext? {
        guard case .cherry(let socket) = store else { return nil }
        let card = files.value?.cards[task.id]
        let role: ModelRole
        let thread: String?
        switch task.phase {
        case .deciding:
            role = .decider
            thread = card?.decider
        case .verifying:
            role = .verifier
            thread = card?.verifier
        case .asking, .waiting, .approval, .ci, .done:
            if let decider = card?.decider, task.phase == .asking || task.phase == .waiting {
                role = .decider
                thread = decider
            } else if let verifier = card?.verifier {
                role = .verifier
                thread = verifier
            } else {
                role = .builder
                thread = card?.builder
            }
        default:
            role = task.list == .verifying ? .verifier : .builder
            thread = role == .verifier ? card?.verifier : card?.builder
        }
        if let thread, !thread.hasPrefix("cf-") { return nil }
        let knownThreads = [card?.builder, card?.verifier, card?.decider].compactMap { $0 }
        if !knownThreads.isEmpty, !knownThreads.contains(where: { $0.hasPrefix("cf-") }) { return nil }
        let showsQuota = [.ready, .building, .verifying].contains(task.list) || task.running
        guard showsQuota || thread != nil || task.list == .needsYou else { return nil }

        let repo = task.repo ?? task.cardRepo
        let project = step9(task.project)
        let chains = Dictionary(uniqueKeysWithValues: ModelRole.allCases.filter(\.isDispatcher).map { role in
            (role, modelChain(role, settings: appSettings, project: project, repo: repo))
        })
        return AgentChatContext(socket: socket, card: task.id, role: role, thread: thread, showsQuota: showsQuota, chains: chains)
    }
}

@MainActor @Observable
final class AgentCardChat {
    enum Command {
        case answer(AgentChatRequest, String)
        case stop
    }

    private(set) var session: AgentChatSession?
    private(set) var transcript = AgentTranscript()
    private(set) var pending: AgentChatRequest?
    private(set) var quotaDeadline: Date?
    private(set) var connectionFailed = false
    private(set) var failedCommand: Command?
    private(set) var busy = false
    private var awaitingRefresh = false
    private var revision = 0

    var controls: AgentChatControls {
        AgentChatControls(state: session?.status.state ?? "", hasPending: pending != nil)
    }

    var canAct: Bool { !busy && !awaitingRefresh && !connectionFailed }

    func follow(_ context: AgentChatContext) async {
        while !Task.isCancelled {
            await refresh(context)
            let interval = session?.status.isActive == true ? 1 : 2
            do {
                try await Task.sleep(for: .seconds(interval))
            } catch {
                return
            }
        }
    }

    private func refresh(_ context: AgentChatContext) async {
        guard !busy else { return }
        let revision = revision
        let previous = session
        let cursor = transcript.cursor
        let read = Task.detached {
            try Self.read(context, previous: previous, cursor: cursor)
        }
        do {
            let update = try await withTaskCancellationHandler {
                try await read.value
            } onCancel: {
                read.cancel()
            }
            guard !Task.isCancelled, revision == self.revision else { return }
            if session?.id != update.session?.id {
                transcript = AgentTranscript()
                failedCommand = nil
            }
            session = update.session
            transcript.append(update.events)
            pending = update.pending
            quotaDeadline = update.quotaDeadline
            connectionFailed = false
            awaitingRefresh = false
        } catch {
            guard !Task.isCancelled, revision == self.revision else { return }
            connectionFailed = true
        }
    }

    func perform(_ command: Command, socket: String) async -> Bool {
        guard canAct, let id = session?.id else { return false }
        busy = true
        revision += 1
        failedCommand = nil
        defer { busy = false }
        do {
            try await Task.detached {
                let client = AgentChatClient(socket: socket)
                switch command {
                case .answer(let request, let text): try client.answer(session: id, request: request, text: text)
                case .stop: try client.stop(session: id)
                }
            }.value
            pending = nil
            awaitingRefresh = true
            return true
        } catch {
            failedCommand = command
            return false
        }
    }

    private struct Update: Sendable {
        let session: AgentChatSession?
        var events: [AgentChatEvent] = []
        var pending: AgentChatRequest?
        var quotaDeadline: Date?
    }

    nonisolated private static func read(_ context: AgentChatContext, previous: AgentChatSession?, cursor: Int64) throws -> Update {
        let client = AgentChatClient(socket: context.socket)
        let sessions = try client.sessions(card: context.card).filter { $0.id.hasPrefix("cf-") }
        let recorded = sessions.last { $0.id == context.thread }
        let session = sessions.last { !$0.status.settled && $0.id == context.thread }
            ?? sessions.last { !$0.status.settled && $0.status.isActive }
            ?? sessions.last { !$0.status.settled && $0.role == context.role.rawValue }
            ?? recorded
            ?? sessions.last
        var update = Update(session: session)
        if let session {
            let sameSession = session.id == previous?.id
            // Drain once on a state change, including the final event that took the session out of running.
            if !sameSession || session.status.isActive || session.status.state != previous?.status.state {
                update.events = try client.events(session: session.id, since: sameSession ? cursor : 0)
            }
            if session.status.pendingRequests > 0, !session.status.settled {
                update.pending = try client.pending(session: session.id).first
            }
        }
        if context.showsQuota, session?.status.state != "running", let limits = try? client.limits() {
            update.quotaDeadline = quotaWait(chain: context.chains[context.role] ?? [], depletedUntil: limits, now: Date())
        }
        return update
    }
}
