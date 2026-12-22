import Foundation
import Testing
@testable import CherryCore

@Suite struct ReadyTaskStartTests {
    @Test("Start sends a request for the selected board and returns the dispatcher result")
    func dispatcherReply() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let inbox = directory.appendingPathComponent("start-requests", isDirectory: true)
        let socket = "/tmp/sample-board.sock"
        let activity = Date(timeIntervalSince1970: 12.345)
        #expect(await ReadyTaskStart.send(card: "CF-12", activity: activity, socket: socket, dispatcher: directory) == .dispatcherUnavailable)
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)

        let operation = Task { await ReadyTaskStart.send(card: "CF-12", activity: activity, socket: socket, dispatcher: directory) }
        defer { operation.cancel() }
        let clock = ContinuousClock()
        // The task above can wait many seconds for a thread while the whole suite runs. The loop ends once the request is there.
        let deadline = clock.now + .seconds(60)
        var file: URL?
        while file == nil && clock.now < deadline {
            file = try FileManager.default.contentsOfDirectory(at: inbox, includingPropertiesForKeys: nil)
                .first { $0.lastPathComponent.hasSuffix(".request.json") }
            if file == nil { try await clock.sleep(for: .milliseconds(10)) }
        }
        let request = try #require(file)
        let fields = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: request)) as? [String: Any])
        #expect(fields["card"] as? String == "CF-12")
        #expect(fields["socket"] as? String == socket)
        #expect(fields["cardActivity"] as? Int == 12_345)
        let response = inbox.appendingPathComponent(request.lastPathComponent.replacingOccurrences(of: ".request.json", with: ".result.json"))
        try Data("\"projectFull\"".utf8).write(to: response, options: .atomic)
        #expect(await operation.value == .projectFull)
        #expect(try FileManager.default.contentsOfDirectory(atPath: inbox.path).isEmpty)
    }
}
