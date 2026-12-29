import Foundation

// CF-324: runs the AI judge locked down. No tools, no MCP servers, no secrets in its environment, a fresh empty
// folder as its working directory, 180 s at most, and one call per diff kept in `RiskState.judgeCache`.
// A failure or an invalid answer is `failed`, which blocks auto-merge.

/// How long the judge may run before it is stopped and counted as failed.
public let RISK_JUDGE_TIMEOUT: TimeInterval = 180
/// Names the judge binary, for the end-to-end test's fake `claude`.
public let RISK_JUDGE_CLAUDE_ENV = "CHERRY_RISK_CLAUDE"
/// The judge's model when the verifier's provider has no proven no-tools mode.
public let riskJudgeDefaultFallback = ResolvedPick(provider: "claude", model: "claude-sonnet-5-5")

/// One judge process: what to run, where, with which environment and prompt on stdin.
public struct JudgeCall: Sendable, Equatable {
    public var executable: String
    public var arguments: [String]
    public var stdin: String
    public var directory: URL
    public var environment: [String: String]
    public var timeout: TimeInterval
    public init(executable: String, arguments: [String], stdin: String, directory: URL, environment: [String: String], timeout: TimeInterval) {
        self.executable = executable; self.arguments = arguments; self.stdin = stdin
        self.directory = directory; self.environment = environment; self.timeout = timeout
    }
}

public enum JudgeRunOutcome: Sendable, Equatable {
    case finished(CommandResult)
    case timedOut
}

/// Runs the judge process. Tests pass a fake; the app passes `ProcessJudgeRunner`.
public protocol JudgeRunner: Sendable {
    func run(_ call: JudgeCall) async -> JudgeRunOutcome
}

/// The judge's `claude` argv: print mode, every built-in tool off (`--tools ""`), only the MCP servers named on
/// the command line (none), JSON output. The prompt goes on stdin, so the diff never lands in argv.
/// Nil for a provider with no proven no-tools mode, `codex` included.
public func judgeArguments(provider: String, model: String, effort: String?) -> [String]? {
    guard provider == "claude" else { return nil }
    var args = ["-p", "--tools", "", "--strict-mcp-config", "--output-format", "json", "--model", model]
    if let effort, !effort.isEmpty { args += ["--effort", effort] }
    return args
}

/// `CHERRY_RISK_CLAUDE` when set and executable, otherwise `findClaude` with the given HOME and PATH.
public func judgeExecutable(env: [String: String]) -> String? {
    if let path = env[RISK_JUDGE_CLAUDE_ENV], !path.isEmpty {
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: path, isDirectory: &isDir), !isDir.boolValue,
           FileManager.default.isExecutableFile(atPath: path) {
            return path
        }
    }
    return findClaude(home: env["HOME"] ?? FileManager.default.homeDirectoryForCurrentUser.path, path: env["PATH"] ?? "")
}

/// The environment without any variable whose name holds TOKEN, KEY or SECRET, in any case.
public func judgeEnvironment(_ env: [String: String]) -> [String: String] {
    env.filter { name, _ in
        let upper = name.uppercased()
        return !upper.contains("TOKEN") && !upper.contains("KEY") && !upper.contains("SECRET")
    }
}

/// Reads `result` out of the `--output-format json` envelope, then validates it with `parseJudge`.
public func unwrapJudgeEnvelope(_ output: String, changedFiles: [String]) -> JudgeStatus {
    let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let object = (try? JSONSerialization.jsonObject(with: Data(trimmed.utf8))) as? [String: Any] else {
        return .failed("judge output is not a JSON envelope")
    }
    if (object["is_error"] as? Bool) == true {
        let detail = (object["result"] as? String) ?? (object["subtype"] as? String) ?? "no detail"
        return .failed("judge reported an error: \(detail)")
    }
    guard let result = object["result"] as? String else { return .failed("judge envelope has no result") }
    return parseJudge(result, changedFiles: changedFiles)
}

/// A new, empty folder under the system's temporary directory.
public func makeJudgeTempDir() throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cherry-risk-judge-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
    return dir
}

/// Runs the judge once per diff `key`, or returns the cached answer. A cut diff is `partial` and never runs.
public func runRiskJudge(
    input: (prompt: String, partial: Bool, key: String),
    changedFiles: [String],
    pick: ResolvedPick,
    fallback: ResolvedPick? = riskJudgeDefaultFallback,
    runner: JudgeRunner,
    makeTempDir: () throws -> URL = makeJudgeTempDir,
    environment: [String: String] = ProcessInfo.processInfo.environment,
    state: inout RiskState
) async -> JudgeStatus {
    if let cached = state.judgeCache[input.key] {
        switch cached {
        case .ok, .failed: return cached
        case .pending, .partial: break
        }
    }
    if input.partial { return .partial }

    var args = judgeArguments(provider: pick.provider, model: pick.model, effort: pick.effort)
    var note: String?
    if args == nil {
        // The fallback is claude, which may share a model family with the builder in some repos. A judge with
        // tools off is still worth more than none, and auto-merge stays blocked when it fails.
        guard let fallback else {
            state.judgeCache[input.key] = .failed("provider cannot run without tools")
            return .failed("provider cannot run without tools")
        }
        args = judgeArguments(provider: fallback.provider, model: fallback.model, effort: fallback.effort ?? pick.effort)
        note = "judge ran on \(fallback.provider): \(pick.provider) cannot run without tools"
    }
    let status = await runOnce(arguments: args, input: input, changedFiles: changedFiles,
                               makeTempDir: makeTempDir, environment: environment, runner: runner)
    let result = noted(status, note)
    state.judgeCache[input.key] = result
    return result
}

private func runOnce(
    arguments: [String]?, input: (prompt: String, partial: Bool, key: String), changedFiles: [String],
    makeTempDir: () throws -> URL, environment: [String: String], runner: JudgeRunner
) async -> JudgeStatus {
    guard let arguments else { return .failed("provider cannot run without tools") }
    guard let executable = judgeExecutable(env: environment) else { return .failed("claude not found") }
    let dir: URL
    do { dir = try makeTempDir() } catch { return .failed("could not make the judge's folder: \(error.localizedDescription)") }
    defer { try? FileManager.default.removeItem(at: dir) }
    // Must start empty, so nothing in it can steer the judge.
    let contents = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? ["?"]
    guard contents.isEmpty else { return .failed("the judge's folder was not empty") }
    let call = JudgeCall(executable: executable, arguments: arguments, stdin: input.prompt, directory: dir,
                         environment: judgeEnvironment(environment), timeout: RISK_JUDGE_TIMEOUT)
    switch await runner.run(call) {
    case .timedOut:
        return .failed("timed out after \(Int(RISK_JUDGE_TIMEOUT)) s")
    case .finished(let r):
        if r.status != 0 && r.out.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let err = r.err.trimmingCharacters(in: .whitespacesAndNewlines)
            return .failed("judge exited with status \(r.status)" + (err.isEmpty ? "" : ": \(String(err.prefix(200)))"))
        }
        return unwrapJudgeEnvelope(r.out, changedFiles: changedFiles)
    }
}

/// Puts the fallback note in front of the verdict's `why` or the failure's reason.
private func noted(_ status: JudgeStatus, _ note: String?) -> JudgeStatus {
    guard let note else { return status }
    switch status {
    case .ok(var v): v.why = "\(note); \(v.why)"; return .ok(v)
    case .failed(let e): return .failed("\(note); \(e)")
    case .pending, .partial: return status
    }
}

#if os(macOS) || os(Linux)
/// Runs the judge with `Process`. The prompt goes in through a file outside the judge's folder, so a process
/// that exits early cannot raise SIGPIPE here. Past the timeout it is sent SIGTERM, then SIGKILL.
public struct ProcessJudgeRunner: JudgeRunner {
    public init() {}

    public func run(_ call: JudgeCall) async -> JudgeRunOutcome {
        await withCheckedContinuation { (cont: CheckedContinuation<JudgeRunOutcome, Never>) in
            DispatchQueue.global().async { cont.resume(returning: Self.runBlocking(call)) }
        }
    }

    private final class Box: @unchecked Sendable { var out = Data(); var err = Data() }

    private static func runBlocking(_ call: JudgeCall) -> JudgeRunOutcome {
        let input = FileManager.default.temporaryDirectory.appendingPathComponent("cherry-risk-prompt-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: input) }
        do { try Data(call.stdin.utf8).write(to: input) } catch {
            return .finished(CommandResult(status: 126, out: "", err: "could not write the prompt: \(error.localizedDescription)"))
        }
        guard let stdin = try? FileHandle(forReadingFrom: input) else {
            return .finished(CommandResult(status: 126, out: "", err: "could not read the prompt back"))
        }
        defer { try? stdin.close() }

        let p = Process(), out = Pipe(), err = Pipe()
        p.executableURL = URL(fileURLWithPath: call.executable)
        p.arguments = call.arguments
        p.currentDirectoryURL = call.directory
        p.environment = call.environment
        p.standardInput = stdin
        p.standardOutput = out
        p.standardError = err
        let done = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in done.signal() }
        do { try launch(p) } catch {
            return .finished(CommandResult(status: 127, out: "", err: "could not start the judge: \(error.localizedDescription)"))
        }
        let box = Box(), readers = DispatchGroup()
        readers.enter()
        DispatchQueue.global().async { box.out = out.fileHandleForReading.readDataToEndOfFile(); readers.leave() }
        readers.enter()
        DispatchQueue.global().async { box.err = err.fileHandleForReading.readDataToEndOfFile(); readers.leave() }

        if done.wait(timeout: .now() + call.timeout) == .timedOut {
            p.terminate()
            if done.wait(timeout: .now() + 5) == .timedOut {
                kill(p.processIdentifier, SIGKILL)
                done.wait()
            }
            _ = readers.wait(timeout: .now() + 5)
            return .timedOut
        }
        readers.wait()
        return .finished(CommandResult(status: p.terminationStatus,
                                       out: String(decoding: box.out, as: UTF8.self),
                                       err: String(decoding: box.err, as: UTF8.self)))
    }
}
#endif
