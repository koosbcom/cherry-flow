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

    @Test("a helper waiting on its own question hands back what it wrote instead of hanging for 30 minutes")
    func waiting() async throws {
        let client = Client(states: [.init(state: "running"), .init(state: "waiting")])
        let answer = try await awaitHelperAnswer(client: client, thread: "cf-example", timeout: 60, clock: TestClock().clock)
        #expect(answer == "An answer")
    }

    @Test("S5 reports the session error and times out a running session")
    func errors() async {
        let broken = Client(states: [.init(state: "error", lastError: "Provider stopped")])
        let running = Client(states: [])
        let cases = [(broken, "Provider stopped"), (running, "The helper did not answer in time.")]
        for (client, message) in cases {
            do {
                _ = try await awaitHelperAnswer(client: client, thread: "cf-example", timeout: 8, clock: TestClock().clock)
                Issue.record("Expected a helper session error")
            } catch {
                #expect(String(describing: error) == message)
                #expect(!String(describing: error).contains("T3"))
            }
            #expect(await client.reads == 0)
        }
    }

    @Test("Read-only requests use the session clone and task start uses the checkout")
    func constructors() throws {
        let clone = URL(fileURLWithPath: "/tmp/example clone")
        let checkout = URL(fileURLWithPath: "/tmp/example checkout")
        let pick = ModelPick(provider: "codex", model: "default", effort: .high)
        let featureRoles: [FeatureRole] = [.interviewer, .planner, .researcher, .refuter]
        let helpers = featureRoles.map { featureStart(role: $0, cwd: clone, title: "Example", prompt: "Read this", pick: pick) } + [
            helperStart(cwd: clone, link: "Example", prompt: "Read this", card: "example-card", pick: pick),
            briefStart(cwd: clone, link: "Example", prompt: "Read this", pick: pick),
            digestStart(cwd: clone, link: "Example", prompt: "Read this", card: "example-card", pick: pick),
            newTaskStart(cwd: clone, prompt: "Read this", pick: pick),
            projectInterviewStart(cwd: clone, title: "Example", prompt: "Read this", pick: pick)
        ]
        #expect(helpers.map(\.role) == [.interviewer, .planner, .researcher, .refuter, .question, .brief, .digest, .newTask, .interviewer])
        let task = taskStart(cwd: checkout, prompt: "Build this", card: "example-card", pick: pick)
        #expect(task.access == .full && task.cwd == checkout)
        for request in helpers { #expect(request.access == .readOnly && request.cwd == clone) }
        for request in helpers + [task] {
            let wire = try JSONEncoder().encode(request)
            let body = try #require(JSONSerialization.jsonObject(with: wire) as? [String: String])
            #expect(body["cwd"] == request.cwd?.path && body["prompt"] == request.prompt && body["card"] == request.card)
            #expect(body["provider"] == "codex" && body["effort"] == "high" && body["model"] == nil)
            #expect(body["access"] == (request.access == .readOnly ? "readOnly" : "full"))
            let json = String(decoding: wire, as: UTF8.self)
            #expect(!json.contains("t3ctl") && !json.contains("--project"))
        }
    }

    @Test("A failed start releases its private empty working directory")
    func failedStart() async throws {
        let client = Client(states: [], rejectStart: true)
        let request = helperStart(cwd: nil, link: "Example", prompt: "Explain this")
        await #expect(throws: HelperSessionError("CherryAgent unavailable")) {
            try await startHelperSession(request, client: client)
        }
        let directory = try #require(await client.requests.first?.cwd)
        #expect(directory.path.hasPrefix("/"))
        #expect(await client.startedInEmptyDirectory)
        #expect(!FileManager.default.fileExists(atPath: directory.path))
    }

    private actor Client: AgentSessionClient {
        var requests: [AgentStartRequest] = []
        var states: [HelperSessionStatus]
        var reads = 0
        var startedInEmptyDirectory = false
        let rejectStart: Bool

        init(states: [HelperSessionStatus], rejectStart: Bool = false) {
            self.states = states
            self.rejectStart = rejectStart
        }

        func start(_ request: AgentStartRequest) throws -> String {
            requests.append(request)
            if let cwd = request.cwd {
                startedInEmptyDirectory = (try? FileManager.default.contentsOfDirectory(atPath: cwd.path)) == []
            }
            if rejectStart { throw HelperSessionError("CherryAgent unavailable") }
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
