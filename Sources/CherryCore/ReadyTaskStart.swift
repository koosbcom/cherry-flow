import Foundation

public enum ReadyTaskStartResult: String, Decodable, Equatable, Sendable {
    case started, notReady, alreadyTracked, projectUnavailable, projectFull, policyBlocked, startFailed
    case unsupportedStore, dispatcherUnavailable, requestFailed, unconfirmed, busy
}

public enum ReadyTaskStart {
    private struct Request: Encodable {
        let card: String
        let cardActivity: Int64
        let socket: String
        let expiresAt: Int64
    }

    public static func send(card: String, activity: Date, socket: String, dispatcher: URL) async -> ReadyTaskStartResult {
        let inbox = dispatcher.appendingPathComponent("start-requests", isDirectory: true)
        guard FileManager.default.fileExists(atPath: inbox.path) else { return .dispatcherUnavailable }
        let requestID = UUID().uuidString.lowercased()
        let request = inbox.appendingPathComponent("\(requestID).request.json")
        let response = inbox.appendingPathComponent("\(requestID).result.json")
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(90)
        let expiresAt = Int64(Date().addingTimeInterval(90).timeIntervalSince1970 * 1_000)

        do {
            let data = try JSONEncoder().encode(Request(card: card, cardActivity: Int64((activity.timeIntervalSince1970 * 1_000).rounded()), socket: socket, expiresAt: expiresAt))
            try data.write(to: request, options: .atomic)
        } catch {
            return .requestFailed
        }

        defer {
            try? FileManager.default.removeItem(at: request)
            try? FileManager.default.removeItem(at: response)
        }
        repeat {
            if let data = try? Data(contentsOf: response),
               let result = try? JSONDecoder().decode(ReadyTaskStartResult.self, from: data) { return result }
            do { try await clock.sleep(for: .milliseconds(500)) }
            catch { return .unconfirmed }
        } while clock.now < deadline
        return .unconfirmed
    }
}
