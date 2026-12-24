import Foundation
import Testing
@testable import CherryCore

@Suite struct HelperTransportTests {
    @Test("S5 starts once through the session client")
    func start() async throws {
        let cwd = URL(fileURLWithPath: "/tmp/example-clone")
        let request = helperStart(cwd: cwd, link: "Example", prompt: "Explain this")
        let client = Client(states: [])
        let thread = try await startHelperSession(request, client: client)
        #expect(thread == "cf-example")
        #expect(await client.requests == [request])
    }

    @Test("S5 reads the last assistant message once the session is idle")
    func answer() async throws {
        let client = Client(states: [.init(state: "running"), .init(state: "idle")])
        let time = TestClock()
        let answer = try await awaitHelperAnswer(client: client, thread: "cf-example", timeout: 8, clock: time.clock)
        #expect(answer == "An answer")
        #expect(await client.reads == 1)
    }

    @Test("S5 reports the session error and times out a running session")
    func errors() async {
        let broken = Client(states: [.init(state: "error", lastError: "Provider stopped")])
        await #expect(throws: HelperSessionError("Provider stopped")) {
            try await awaitHelperAnswer(client: broken, thread: "cf-example", timeout: 8, clock: TestClock().clock)
        }
        #expect(await broken.reads == 0)
        await #expect(throws: HelperSessionError("The helper did not answer in time.")) {
            try await awaitHelperAnswer(client: Client(states: []), thread: "cf-example", timeout: 8, clock: TestClock().clock)
        }
    }

    private actor Client: AgentSessionClient {
        var requests: [AgentStartRequest] = []
        var states: [HelperSessionStatus]
        var reads = 0

        init(states: [HelperSessionStatus]) { self.states = states }

        func start(_ request: AgentStartRequest) -> String {
            requests.append(request)
            return "cf-example"
        }

        func status(_ thread: String) -> HelperSessionStatus {
            states.isEmpty ? .init(state: "running") : states.removeFirst()
        }

        func last(_ thread: String) -> String? {
            reads += 1
            return "An answer"
        }
    }

    private actor TestClock {
        var elapsed: TimeInterval = 0

        nonisolated var clock: HelperAnswerClock {
            .init(now: { await self.elapsed }, sleep: { await self.advance($0) })
        }

        func advance(_ seconds: TimeInterval) { elapsed += seconds }
    }
}
