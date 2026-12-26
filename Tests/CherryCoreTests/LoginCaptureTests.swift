import Foundation
import Synchronization
import Testing
@testable import CherryCore

/// Stands in for the sign-in command: prints the given lines, records what the capture sends it, and stays running
/// until terminated unless `exit` is set.
private final class FakeLoginProcess: LoginProcess {
    struct Record {
        var args: [String] = []
        var environment: [String: String] = [:]
        var writes: [String] = []
        var terminated = false
        var launches = 0
        var terminating = false
        var exit: Int32?
        var continuation: AsyncStream<String>.Continuation?
    }

    let record = Mutex(Record())
    private let lines: [String]
    private let exit: Int32?
    private let onStart: @Sendable ([String: String]) -> Void
    /// How long `terminate` takes before the child is gone, like a real child that needs a moment to exit.
    let terminateDelay: Duration

    init(lines: [String], exit: Int32? = nil, terminateDelay: Duration = .zero, onStart: @escaping @Sendable ([String: String]) -> Void = { _ in }) {
        self.lines = lines
        self.terminateDelay = terminateDelay
        self.exit = exit
        self.onStart = onStart
    }

    var exitStatus: Int32? { record.withLock { $0.exit } }

    func start(_ args: [String], environment: [String: String]) -> AsyncStream<String> {
        let (stream, continuation) = AsyncStream<String>.makeStream()
        // Like LiveLoginProcess, a new launch forgets the previous child.
        record.withLock {
            $0.args = args
            $0.environment = environment
            $0.continuation = continuation
            $0.exit = nil
            $0.terminated = false
            $0.launches += 1
        }
        onStart(environment)
        for line in lines { continuation.yield(line) }
        if let exit {
            record.withLock { $0.exit = exit }
            continuation.finish()
        }
        return stream
    }

    func write(_ text: String) {
        record.withLock { $0.writes.append(text) }
    }

    func terminate() {
        record.withLock { $0.terminating = true }
        if terminateDelay > .zero { usleep(UInt32(terminateDelay.components.attoseconds / 1_000_000_000_000)) }
        let continuation = record.withLock { state -> AsyncStream<String>.Continuation? in
            state.terminated = true
            state.exit = 15
            return state.continuation
        }
        continuation?.finish()
    }
}

/// Collects log lines and counts the status checks and the time the fake clock has moved.
private final class Probe: Sendable {
    let logs = Mutex<[String]>([])
    let checks = Mutex(0)
    let waited = Mutex(Duration.zero)

    func log(_ line: String) { logs.withLock { $0.append(line) } }
    @Sendable func now() -> Duration { waited.withLock { $0 } }
}

@Suite struct LoginCaptureTests {
    private let testsFolder = URL(fileURLWithPath: #filePath).deletingLastPathComponent()

    private func fixtureLines(_ name: String) throws -> [String] {
        let text = try String(contentsOf: testsFolder.appendingPathComponent("Fixtures/tool-sources/\(name)"), encoding: .utf8)
        return text.components(separatedBy: "\n")
    }

    private let tools = LoginTools(path: { "/invented/bin/\($0.binary)" }, environment: ["HOME": "/invented/home", "PATH": "/usr/bin"])

    /// A fake clock: each pause moves it by the whole step after a short real sleep, so the output reader keeps up.
    /// A pause cancelled before it ends moves nothing, like a real sleep cut short.
    private func pause(_ probe: Probe) -> @Sendable (Duration) async -> Void {
        { step in
            try? await Task.sleep(for: .milliseconds(1))
            guard !Task.isCancelled else { return }
            probe.waited.withLock { $0 += step }
        }
    }

    private func status(_ probe: Probe, connectedOn cycle: Int? = nil) -> @Sendable (LoginTarget) async -> AgentLoginState {
        { _ in
            let count = probe.checks.withLock { $0 += 1; return $0 }
            return count == cycle ? .connected : .signedOut
        }
    }

    /// Reads events until the stream ends; cancels after the first page or code so tests that only look at capture end quickly.
    private func collect(_ stream: AsyncStream<LoginEvent>, cancelling capture: LoginCapture? = nil) async -> [LoginEvent] {
        var events: [LoginEvent] = []
        for await event in stream {
            events.append(event)
            switch event {
            case .open, .deviceCode: capture?.cancel()
            default: break
            }
        }
        return events
    }

    @Test("URL pela saída")
    func urlFromOutput() async throws {
        let probe = Probe()
        let process = FakeLoginProcess(lines: try fixtureLines("codex-login.txt"))
        let capture = LoginCapture(log: probe.log)
        let events = await collect(
            capture.start(.agent(.codex), tools: tools, process: process, status: status(probe), pause: pause(probe), now: probe.now),
            cancelling: capture
        )
        let open = try #require(events.first)
        guard case let .open(url) = open else {
            Issue.record("expected .open, got \(open)")
            return
        }
        #expect(url.host == "auth.openai.com")
        #expect(url.scheme == "https")
        #expect(events.last == .problem(.loginCancelled))
        #expect(process.record.withLock { $0.args } == ["/invented/bin/codex", "login"])
        #expect(probe.logs.withLock { $0 }.contains("login url captured auth.openai.com"))
    }

    @Test("URL pelo BROWSER")
    func urlFromBrowserScript() async throws {
        let probe = Probe()
        let page = try #require(fixtureLines("claude-login-browser.txt").first)
        let seen = Mutex<(dir: Int?, file: Int?, script: String?)>((nil, nil, nil))
        // The CLI calls the BROWSER program with the page, as Claude Code does; the real script runs.
        let process = FakeLoginProcess(lines: []) { environment in
            guard let script = environment["BROWSER"] else { return }
            let run = Process()
            run.executableURL = URL(fileURLWithPath: "/bin/sh")
            run.arguments = [script, page]
            try? run.run()
            run.waitUntilExit()
            let dir = URL(fileURLWithPath: script).deletingLastPathComponent()
            let manager = FileManager.default
            let dirMode = (try? manager.attributesOfItem(atPath: dir.path)[.posixPermissions]) as? Int
            let fileMode = (try? manager.attributesOfItem(atPath: dir.appendingPathComponent("url").path)[.posixPermissions]) as? Int
            seen.withLock { $0 = (dirMode, fileMode, script) }
        }
        let capture = LoginCapture(log: probe.log)
        let events = await collect(
            capture.start(.agent(.claudeAgent), tools: tools, process: process, status: status(probe), pause: pause(probe), now: probe.now),
            cancelling: capture
        )
        #expect(events == [.open(try #require(URL(string: page))), .problem(.loginCancelled)])
        let recorded = seen.withLock { $0 }
        let script = try #require(recorded.script)
        #expect(script != "/usr/bin/open")
        #expect(!script.contains("/usr/bin/open"))
        #expect(recorded.dir == 0o700)
        #expect(recorded.file == 0o600)
        // The temporary folder is gone once the sign-in ends.
        #expect(!FileManager.default.fileExists(atPath: URL(fileURLWithPath: script).deletingLastPathComponent().path))
        #expect(probe.logs.withLock { $0 }.contains("login url captured claude.com"))
    }

    @Test("host fora da lista")
    func hostOutsideTheListIsIgnored() async throws {
        let probe = Probe()
        let process = FakeLoginProcess(lines: [
            "Starting local login server on http://localhost:1455.",
            "https://auth.openai.example/oauth/authorize?state=invented",
            "http://auth.openai.com/oauth/authorize?state=invented",
            "https://auth.openai.com:8443/oauth/authorize?state=invented",
        ])
        let capture = LoginCapture(log: probe.log)
        let events = await collect(
            capture.start(.agent(.codex), tools: tools, process: process, status: status(probe, connectedOn: 3), pause: pause(probe), now: probe.now)
        )
        #expect(events == [.connected])
        #expect(!probe.logs.withLock { $0 }.contains { $0.hasPrefix("login url captured") })
    }

    @Test("código do GitHub")
    func githubDeviceCode() async throws {
        let probe = Probe()
        let process = FakeLoginProcess(lines: [
            "",
            "! First copy your one-time code: ABCD-1234",
            "Press Enter to open https://github.com/login/device in your browser...",
        ])
        // gh waits for Enter when it has a terminal; the capture sends it whenever the source says so.
        let base = try #require(toolSource(.gh).login)
        let source = LoginSource(
            arguments: base.arguments, urlCapture: base.urlCapture, needsEnter: true, opensSystemBrowser: base.opensSystemBrowser,
            callback: base.callback, allowedHosts: base.allowedHosts, window: base.window
        )
        let github = LoginTools(path: tools.path, source: { _ in source }, environment: tools.environment)
        let capture = LoginCapture(log: probe.log)
        let events = await collect(
            capture.start(.github, tools: github, process: process, status: status(probe), pause: pause(probe), now: probe.now),
            cancelling: capture
        )
        #expect(events == [.deviceCode("ABCD-1234", try #require(URL(string: "https://github.com/login/device"))), .problem(.loginCancelled)])
        #expect(process.record.withLock { $0.writes } == ["\n"])
        #expect(process.record.withLock { $0.args } == ["/invented/bin/gh"] + base.arguments)
        #expect(process.record.withLock { $0.environment["GH_PROMPT_DISABLED"] } == "1")
    }

    @Test("código do GitHub com a fixture do D2, sem Enter")
    func githubDeviceCodeFromFixture() async throws {
        let probe = Probe()
        let process = FakeLoginProcess(lines: try fixtureLines("gh-login.txt"))
        let capture = LoginCapture(log: probe.log)
        let events = await collect(
            capture.start(.github, tools: tools, process: process, status: status(probe), pause: pause(probe), now: probe.now),
            cancelling: capture
        )
        #expect(events.first == .deviceCode("AB12-CD34", try #require(URL(string: "https://github.com/login/device"))))
        // D2: without a terminal gh never waits for Enter.
        #expect(process.record.withLock { $0.writes }.isEmpty)
    }

    @Test("conectado pelo status")
    func connectedByStatus() async throws {
        let probe = Probe()
        let process = FakeLoginProcess(lines: [])
        let capture = LoginCapture(log: probe.log)
        let events = await collect(
            capture.start(.agent(.antigravity), tools: tools, process: process, status: status(probe, connectedOn: 3), pause: pause(probe), now: probe.now)
        )
        #expect(events == [.connected])
        #expect(probe.checks.withLock { $0 } == 3)
        #expect(process.record.withLock { $0.terminated })
        #expect(probe.logs.withLock { $0 } == ["login started", "login connected"])
    }

    @Test("chave de API no status")
    func apiKeyStatusFails() async {
        let probe = Probe()
        let process = FakeLoginProcess(lines: [])
        let events = await collect(
            LoginCapture(log: probe.log).start(.agent(.codex), tools: tools, process: process, status: { _ in .apiKeyLogin }, pause: pause(probe), now: probe.now)
        )
        #expect(events == [.problem(.loginFailed)])
        #expect(process.record.withLock { $0.terminated })
    }

    @Test("processo sai com erro")
    func processFailsFirst() async {
        let probe = Probe()
        let process = FakeLoginProcess(lines: [], exit: 1)
        let events = await collect(
            LoginCapture(log: probe.log).start(.agent(.claudeAgent), tools: tools, process: process, status: status(probe), pause: pause(probe), now: probe.now)
        )
        #expect(events == [.problem(.loginFailed)])
    }

    @Test("cancelado")
    func cancelled() async {
        let probe = Probe()
        let process = FakeLoginProcess(lines: [])
        let capture = LoginCapture(log: probe.log)
        let stream = capture.start(.agent(.codex), tools: tools, process: process, status: status(probe), pause: pause(probe), now: probe.now)
        capture.cancel()
        let events = await collect(stream)
        #expect(events == [.problem(.loginCancelled)])
        #expect(probe.logs.withLock { $0 }.contains("login cancelled"))
    }

    @Test("tempo esgotado")
    func timedOut() async {
        let probe = Probe()
        let process = FakeLoginProcess(lines: [])
        let events = await collect(
            LoginCapture(log: probe.log).start(.github, tools: tools, process: process, status: status(probe), pause: pause(probe), now: probe.now)
        )
        #expect(events == [.problem(.loginTimedOut)])
        #expect(probe.waited.withLock { $0 } >= LoginCapture.loginTimeout)
        #expect(probe.waited.withLock { $0 } <= LoginCapture.loginTimeout + LoginCapture.pollInterval)
        #expect(process.record.withLock { $0.terminated })
    }

    @Test("não registra a saída")
    func neverLogsOutput() async throws {
        let probe = Probe()
        let token = "gho_inventedToken0000000000000000000000"
        let process = FakeLoginProcess(lines: try fixtureLines("codex-login.txt") + ["access_token=\(token)", "Successfully logged in"])
        let capture = LoginCapture(log: probe.log)
        let events = await collect(
            capture.start(.agent(.codex), tools: tools, process: process, status: status(probe, connectedOn: 3), pause: pause(probe), now: probe.now)
        )
        #expect(events.last == .connected)
        let logs = probe.logs.withLock { $0 }
        #expect(!logs.joined(separator: "\n").contains(token))
        #expect(!logs.joined(separator: "\n").contains("invented-state"))
        let allowed: Set = ["login started", "login url captured auth.openai.com", "login connected", "login cancelled"]
        #expect(logs.allSatisfy(allowed.contains))
    }

    @Test("relógio parte do start e confirmação atrasada é rejeitada")
    func lateConfirmationTimesOut() async {
        let probe = Probe()
        let process = FakeLoginProcess(lines: [])
        // The check itself takes the clock past 5 minutes, then says connected.
        let status: @Sendable (LoginTarget) async -> AgentLoginState = { _ in
            probe.waited.withLock { $0 += .seconds(302) }
            return .connected
        }
        let events = await collect(LoginCapture(log: probe.log).start(.agent(.codex), tools: tools, process: process, status: status, pause: pause(probe), now: probe.now))
        #expect(events == [.problem(.loginTimedOut)])
        #expect(process.record.withLock { $0.terminated })
    }

    @Test("o prazo conta a partir do start")
    func deadlineStartsAtStart() async {
        let probe = Probe()
        let process = FakeLoginProcess(lines: [])
        let capture = LoginCapture(log: probe.log)
        let stream = capture.start(.agent(.codex), tools: tools, process: process, status: status(probe, connectedOn: 1), pause: pause(probe), now: probe.now)
        // Time passes before the first check runs.
        probe.waited.withLock { $0 += .seconds(301) }
        #expect(await collect(stream) == [.problem(.loginTimedOut)])
    }

    @Test("status que não responde não segura o login")
    func pendingStatusTimesOut() async {
        let probe = Probe()
        let process = FakeLoginProcess(lines: [])
        let status: @Sendable (LoginTarget) async -> AgentLoginState = { _ in
            try? await Task.sleep(for: .seconds(60))
            return .connected
        }
        let events = await collect(LoginCapture(log: probe.log).start(.github, tools: tools, process: process, status: status, pause: pause(probe), now: probe.now))
        #expect(events == [.problem(.loginTimedOut)])
        #expect(probe.now() >= LoginCapture.loginTimeout)
    }

    @Test("saída com erro antes da confirmação falha")
    func failedExitBeforeConnectedStatus() async {
        let probe = Probe()
        let process = FakeLoginProcess(lines: [], exit: 1)
        let events = await collect(
            LoginCapture(log: probe.log).start(.agent(.codex), tools: tools, process: process, status: { _ in .connected }, pause: pause(probe), now: probe.now)
        )
        #expect(events == [.problem(.loginFailed)])
    }

    @Test("nova tentativa não é concluída pela anterior")
    func retryIsItsOwnAttempt() async {
        let probe = Probe()
        let capture = LoginCapture(log: probe.log)
        let firstChecking = Mutex(false)
        // The first attempt's check answers connected, but only after the retry began.
        let slowConnected: @Sendable (LoginTarget) async -> AgentLoginState = { _ in
            firstChecking.withLock { $0 = true }
            try? await Task.sleep(for: .milliseconds(150))
            return .connected
        }
        let first = capture.start(.agent(.codex), tools: tools, process: FakeLoginProcess(lines: []), status: slowConnected, pause: pause(probe), now: probe.now)
        while !firstChecking.withLock({ $0 }) { try? await Task.sleep(for: .milliseconds(1)) }
        capture.cancel()
        #expect(await collect(first) == [.problem(.loginCancelled)])

        let retryChecks = Mutex(0)
        let signedOut: @Sendable (LoginTarget) async -> AgentLoginState = { _ in
            retryChecks.withLock { $0 += 1 }
            return .signedOut
        }
        let retryProcess = FakeLoginProcess(lines: [])
        let retry = capture.start(.agent(.codex), tools: tools, process: retryProcess, status: signedOut, pause: pause(probe), now: probe.now)
        // Long enough for the first attempt's check to come back.
        try? await Task.sleep(for: .milliseconds(300))
        capture.cancel()
        #expect(await collect(retry) == [.problem(.loginCancelled)])
        #expect(retryChecks.withLock { $0 } > 0)
    }

    @Test("cancelar durante a busca do CLI não abre o processo")
    func cancelDuringLookupLaunchesNothing() async {
        let probe = Probe()
        let capture = LoginCapture(log: probe.log)
        let lookingUp = Mutex(false)
        let release = Mutex(false)
        let slowTools = LoginTools(path: { tool in
            lookingUp.withLock { $0 = true }
            while !release.withLock({ $0 }) { usleep(1_000) }
            return "/invented/bin/\(tool.binary)"
        }, environment: [:])
        let process = FakeLoginProcess(lines: [])
        let stream = capture.start(.agent(.codex), tools: slowTools, process: process, status: status(probe), pause: pause(probe), now: probe.now)
        while !lookingUp.withLock({ $0 }) { try? await Task.sleep(for: .milliseconds(1)) }
        capture.cancel()
        release.withLock { $0 = true }
        #expect(await collect(stream) == [.problem(.loginCancelled)])
        try? await Task.sleep(for: .milliseconds(50))
        #expect(process.record.withLock { $0.args }.isEmpty)
        #expect(!process.record.withLock { $0.terminated })
    }

    @Test("CLI encontrado depois do prazo não abre o processo")
    func lookupPastDeadlineLaunchesNothing() async {
        let probe = Probe()
        let lateTools = LoginTools(path: { tool in
            probe.waited.withLock { $0 += .seconds(301) }
            return "/invented/bin/\(tool.binary)"
        }, environment: [:])
        let process = FakeLoginProcess(lines: [])
        let events = await collect(
            LoginCapture(log: probe.log).start(.agent(.codex), tools: lateTools, process: process, status: status(probe, connectedOn: 1), pause: pause(probe), now: probe.now)
        )
        #expect(events == [.problem(.loginTimedOut)])
        #expect(process.record.withLock { $0.launches } == 0)
    }

    @Test("saída com erro durante a consulta vence a confirmação")
    func failedExitDuringStatusCheck() async {
        let probe = Probe()
        let process = FakeLoginProcess(lines: [])
        let status: @Sendable (LoginTarget) async -> AgentLoginState = { _ in
            process.record.withLock { $0.exit = 1 }
            return .connected
        }
        let events = await collect(
            LoginCapture(log: probe.log).start(.agent(.codex), tools: tools, process: process, status: status, pause: pause(probe), now: probe.now)
        )
        #expect(events == [.problem(.loginFailed)])
    }

    @Test("o fim da tentativa anterior não encerra o processo da nova")
    func previousAttemptDoesNotStopTheRetry() async {
        let probe = Probe()
        let capture = LoginCapture(log: probe.log)
        let process = FakeLoginProcess(lines: [], terminateDelay: .milliseconds(100))
        let first = capture.start(.agent(.codex), tools: tools, process: process, status: status(probe), pause: pause(probe), now: probe.now)
        while process.record.withLock({ $0.launches }) == 0 { try? await Task.sleep(for: .milliseconds(1)) }
        // The first attempt is still stopping the shared process when the retry starts.
        let cancelling = Task.detached { capture.cancel() }
        while !process.record.withLock({ $0.terminating }) { try? await Task.sleep(for: .milliseconds(1)) }
        // The retry confirms only after the slow stop of the first attempt would have landed.
        let begun = ContinuousClock.now
        let retryStatus: @Sendable (LoginTarget) async -> AgentLoginState = { _ in
            ContinuousClock.now - begun >= .milliseconds(250) ? .connected : .signedOut
        }
        let retry = capture.start(.agent(.codex), tools: tools, process: process, status: retryStatus, pause: pause(probe), now: probe.now)
        await cancelling.value
        _ = await collect(first)
        let events = await collect(retry)
        #expect(events == [.connected])
    }

    @Test("primeira URL https da linha")
    func pageParsing() throws {
        let allowed = [try #require(URL(string: "https://github.com"))]
        #expect(firstAllowedPage(in: "Open https://github.com/login/device.", allowed: allowed)?.absoluteString == "https://github.com/login/device")
        #expect(firstAllowedPage(in: "http://localhost:1455 https://github.com/x", allowed: allowed)?.path == "/x")
        #expect(firstAllowedPage(in: "http://github.com/x", allowed: allowed) == nil)
        #expect(deviceCode(in: "code (AB12-CD34) copied") == "AB12-CD34")
        #expect(deviceCode(in: "XABCD-12345") == nil)
    }

    #if os(macOS) || os(Linux)
    @Test("processo real: linhas de stdout e stderr, Enter e código de saída")
    func liveProcess() async throws {
        let process = LiveLoginProcess()
        let lines = process.start(["/bin/sh", "-c", "echo one; echo two >&2; read answer; echo \"got $answer\"; exit 3"], environment: [:])
        process.write("yes\n")
        var seen: [String] = []
        for await line in lines { seen.append(line) }
        #expect(seen == ["one", "two", "got yes"])
        for _ in 0..<200 where process.exitStatus == nil { try await Task.sleep(for: .milliseconds(10)) }
        #expect(process.exitStatus == 3)

        // The same object launched again forgets the first child's status while the new one runs.
        _ = process.start(["/bin/sleep", "5"], environment: [:])
        #expect(process.exitStatus == nil)
        try await Task.sleep(for: .milliseconds(100))
        #expect(process.exitStatus == nil)
        process.terminate()
        for _ in 0..<200 where process.exitStatus == nil { try await Task.sleep(for: .milliseconds(10)) }
        #expect(process.exitStatus == 15)
    }

    @Test("processo real: Enter depois que o filho fechou a entrada não derruba o app")
    func liveProcessClosedInput() async throws {
        let process = LiveLoginProcess()
        let lines = process.start(["/bin/sh", "-c", "exec 0<&-; echo closed; sleep 0.3; echo done"], environment: [:])
        var iterator = lines.makeAsyncIterator()
        #expect(await iterator.next() == "closed")
        for _ in 0..<5 { process.write("\n") }
        #expect(await iterator.next() == "done")
        for _ in 0..<200 where process.exitStatus == nil { try await Task.sleep(for: .milliseconds(10)) }
        #expect(process.exitStatus == 0)
    }
    #endif
}
