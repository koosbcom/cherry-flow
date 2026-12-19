import Foundation
import Testing
@testable import CherryCore

// CF-324: the AI judge runs locked down: no tools, no secrets, a fresh empty folder, 180 s, one call per diff.

/// Records every call and what the folder looked like when it was handed over. `seconds` is the fake clock:
/// how long the pretend process takes; past the call's timeout it reports a timeout, as the real runner does.
private final class FakeRunner: JudgeRunner, @unchecked Sendable {
    var calls: [JudgeCall] = []
    var dirExisted: [Bool] = []
    var dirContents: [[String]] = []
    let seconds: Double
    let out: String
    init(out: String, seconds: Double = 3) { self.out = out; self.seconds = seconds }
    func run(_ call: JudgeCall) async -> JudgeRunOutcome {
        calls.append(call)
        var isDir: ObjCBool = false
        dirExisted.append(FileManager.default.fileExists(atPath: call.directory.path, isDirectory: &isDir) && isDir.boolValue)
        dirContents.append((try? FileManager.default.contentsOfDirectory(atPath: call.directory.path)) ?? ["<unreadable>"])
        if seconds > call.timeout { return .timedOut }
        return .finished(CommandResult(status: 0, out: out, err: ""))
    }
}

private let verdictJSON = #"{"blastRadius":"medium","door":"two-way","why":"touches one module","evidence":[{"file":"Sources/A.swift","line":3,"note":"new branch"}]}"#

/// The `--output-format json` envelope around a verdict.
private func envelope(_ result: String) -> String {
    let data = try! JSONSerialization.data(withJSONObject: ["type": "result", "is_error": false, "result": result])
    return String(data: data, encoding: .utf8)!
}

/// A fake `claude` script on disk, so `CHERRY_RISK_CLAUDE` points at something executable.
private func fakeClaude() throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cf324-bin-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let file = dir.appendingPathComponent("claude")
    try "#!/bin/sh\necho '{}'\n".write(to: file, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
    return file
}

private func makeDir() throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cf324-judge-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

private let input = (prompt: "judge this diff", partial: false, key: "key-1")
private let files = ["Sources/A.swift"]
private let claudePick = ResolvedPick(provider: "claude", model: "claude-opus-5-5", effort: "high")
private let codexPick = ResolvedPick(provider: "codex", model: "gpt-6.2-sol", effort: "medium")

@Suite struct RiskJudgeRunTests {
    @Test("claude runs with no tools") func claudeRunsWithNoTools() throws {
        let args = try #require(judgeArguments(provider: "claude", model: "claude-opus-5-5", effort: "high"))
        let tools = try #require(args.firstIndex(of: "--tools"))
        #expect(args[tools + 1] == "")
        #expect(args.contains("--strict-mcp-config"))
        #expect(args.contains("-p"))
        let format = try #require(args.firstIndex(of: "--output-format"))
        #expect(args[format + 1] == "json")
        let model = try #require(args.firstIndex(of: "--model"))
        #expect(args[model + 1] == "claude-opus-5-5")
        for banned in ["--allowedTools", "--dangerously-skip-permissions", "--mcp-config", "--add-dir"] {
            #expect(!args.contains(banned))
        }
        #expect(judgeArguments(provider: "codex", model: "gpt-6.2-sol", effort: "medium") == nil)
        #expect(judgeArguments(provider: "gemini", model: "x", effort: nil) == nil)
    }

    @Test("judge runs in an empty folder without secrets") func emptyFolderWithoutSecrets() async throws {
        let bin = try fakeClaude()
        let runner = FakeRunner(out: envelope(verdictJSON))
        var state = RiskState()
        var made: URL?
        let env = ["CHERRY_RISK_CLAUDE": bin.path, "PATH": "/usr/bin:/bin", "HOME": "/Users/someone",
                   "GITHUB_TOKEN": "x", "ANTHROPIC_API_KEY": "x", "MY_SECRET_VALUE": "x", "gh_token": "x", "LANG": "en_US.UTF-8"]
        let status = await runRiskJudge(input: input, changedFiles: files, pick: claudePick, runner: runner,
                                        makeTempDir: { let d = try makeDir(); made = d; return d },
                                        environment: env, state: &state)
        guard case .ok = status else { Issue.record("expected ok, got \(status)"); return }
        let call = try #require(runner.calls.first)
        #expect(call.directory == made)
        #expect(runner.dirExisted == [true])
        #expect(runner.dirContents == [[]])
        let repo = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).standardizedFileURL.path
        #expect(call.directory.standardizedFileURL.path != repo)
        #expect(!call.directory.standardizedFileURL.path.hasPrefix(repo + "/"))
        for name in call.environment.keys {
            let upper = name.uppercased()
            #expect(!upper.contains("TOKEN") && !upper.contains("KEY") && !upper.contains("SECRET"), "\(name) reached the judge")
        }
        #expect(call.environment["PATH"] == "/usr/bin:/bin")
        #expect(call.stdin == input.prompt)
        #expect(!call.arguments.contains(input.prompt))
        // The folder is gone once the judge is done.
        #expect(!FileManager.default.fileExists(atPath: try #require(made).path))
    }

    @Test("codex verifier falls back to claude") func codexFallsBackToClaude() async throws {
        let bin = try fakeClaude()
        let runner = FakeRunner(out: envelope(verdictJSON))
        var state = RiskState()
        let status = await runRiskJudge(input: input, changedFiles: files, pick: codexPick,
                                        fallback: ResolvedPick(provider: "claude", model: "claude-sonnet-5-5"),
                                        runner: runner, makeTempDir: makeDir,
                                        environment: ["CHERRY_RISK_CLAUDE": bin.path], state: &state)
        let call = try #require(runner.calls.first)
        #expect(call.executable == bin.path)
        let model = try #require(call.arguments.firstIndex(of: "--model"))
        #expect(call.arguments[model + 1] == "claude-sonnet-5-5")
        // The fallback keeps the verifier's effort.
        let effort = try #require(call.arguments.firstIndex(of: "--effort"))
        #expect(call.arguments[effort + 1] == "medium")
        guard case .ok(let v) = status else { Issue.record("expected ok, got \(status)"); return }
        #expect(v.why.hasPrefix("judge ran on claude: codex cannot run without tools"))
        #expect(v.blastRadius == .medium)

        // The default fallback is claude-sonnet-5-5.
        let again = FakeRunner(out: envelope(verdictJSON))
        var fresh = RiskState()
        _ = await runRiskJudge(input: input, changedFiles: files, pick: codexPick, runner: again, makeTempDir: makeDir,
                               environment: ["CHERRY_RISK_CLAUDE": bin.path], state: &fresh)
        let defaultCall = try #require(again.calls.first)
        #expect(defaultCall.arguments.contains("claude-sonnet-5-5"))

        // No fallback: failed, and nothing runs.
        let none = FakeRunner(out: envelope(verdictJSON))
        var other = RiskState()
        let failed = await runRiskJudge(input: input, changedFiles: files, pick: codexPick, fallback: nil,
                                        runner: none, makeTempDir: makeDir,
                                        environment: ["CHERRY_RISK_CLAUDE": bin.path], state: &other)
        #expect(failed == .failed("provider cannot run without tools"))
        #expect(none.calls.isEmpty)
    }

    @Test("judge called once per diff") func oncePerDiff() async throws {
        let bin = try fakeClaude()
        let runner = FakeRunner(out: envelope(verdictJSON))
        var state = RiskState()
        var results: [JudgeStatus] = []
        for _ in 0..<3 {
            results.append(await runRiskJudge(input: input, changedFiles: files, pick: claudePick, runner: runner,
                                              makeTempDir: makeDir, environment: ["CHERRY_RISK_CLAUDE": bin.path], state: &state))
        }
        #expect(runner.calls.count == 1)
        #expect(Set(results.map(\.status)) == ["ok"])
        #expect(results[0] == results[2])
        #expect(state.judgeCache[input.key] == results[0])

        // A cut diff is partial and never runs.
        let partial = await runRiskJudge(input: (prompt: "p", partial: true, key: "key-2"), changedFiles: files, pick: claudePick,
                                         runner: runner, makeTempDir: makeDir, environment: ["CHERRY_RISK_CLAUDE": bin.path], state: &state)
        #expect(partial == .partial)
        #expect(runner.calls.count == 1)
    }

    @Test("timeout is failed") func timeoutIsFailed() async throws {
        let bin = try fakeClaude()
        let runner = FakeRunner(out: envelope(verdictJSON), seconds: 181)
        var state = RiskState()
        var made: URL?
        let status = await runRiskJudge(input: input, changedFiles: files, pick: claudePick, runner: runner,
                                        makeTempDir: { let d = try makeDir(); made = d; return d },
                                        environment: ["CHERRY_RISK_CLAUDE": bin.path], state: &state)
        #expect(status == .failed("timed out after 180 s"))
        #expect(runner.calls.first?.timeout == 180)
        #expect(state.judgeCache[input.key] == .failed("timed out after 180 s"))
        #expect(!FileManager.default.fileExists(atPath: try #require(made).path))

        // Under the limit it is ok.
        let quick = FakeRunner(out: envelope(verdictJSON), seconds: 179)
        var fresh = RiskState()
        let ok = await runRiskJudge(input: input, changedFiles: files, pick: claudePick, runner: quick,
                                    makeTempDir: makeDir, environment: ["CHERRY_RISK_CLAUDE": bin.path], state: &fresh)
        #expect(ok.status == "ok")
    }

    @Test("CHERRY_RISK_CLAUDE picks the judge binary") func envPicksBinary() async throws {
        let bin = try fakeClaude()
        #expect(judgeExecutable(env: ["CHERRY_RISK_CLAUDE": bin.path]) == bin.path)
        // Not executable, or missing: back to findClaude, which here finds nothing.
        let plain = bin.deletingLastPathComponent().appendingPathComponent("plain")
        try "x".write(to: plain, atomically: true, encoding: .utf8)
        #expect(judgeExecutable(env: ["CHERRY_RISK_CLAUDE": plain.path, "HOME": "/nonexistent-cf324", "PATH": ""]) != plain.path)
        #expect(judgeExecutable(env: ["CHERRY_RISK_CLAUDE": "/nonexistent-cf324/claude", "HOME": "/nonexistent-cf324", "PATH": ""])
                == findClaude(home: "/nonexistent-cf324", path: ""))
        // An empty PATH entry at a folder holding `claude` is found by findClaude.
        let found = judgeExecutable(env: ["HOME": "/nonexistent-cf324", "PATH": bin.deletingLastPathComponent().path])
        #expect(found == findClaude(home: "/nonexistent-cf324", path: bin.deletingLastPathComponent().path))

        let runner = FakeRunner(out: envelope(verdictJSON))
        var state = RiskState()
        _ = await runRiskJudge(input: input, changedFiles: files, pick: claudePick, runner: runner, makeTempDir: makeDir,
                               environment: ["CHERRY_RISK_CLAUDE": bin.path], state: &state)
        #expect(runner.calls.first?.executable == bin.path)
    }

    @Test("json envelope is unwrapped") func envelopeIsUnwrapped() async throws {
        #expect(unwrapJudgeEnvelope(envelope(verdictJSON), changedFiles: files).status == "ok")
        guard case .failed = unwrapJudgeEnvelope(#"{"is_error":true}"#, changedFiles: files) else {
            Issue.record("is_error should fail"); return
        }
        guard case .failed = unwrapJudgeEnvelope(#"{"type":"result"}"#, changedFiles: files) else {
            Issue.record("missing result should fail"); return
        }
        guard case .failed = unwrapJudgeEnvelope("not json", changedFiles: files) else {
            Issue.record("non-JSON should fail"); return
        }
        // The verdict in a bare object (no envelope) is not accepted: `result` is read first.
        guard case .failed = unwrapJudgeEnvelope(verdictJSON, changedFiles: files) else {
            Issue.record("bare verdict should fail"); return
        }

        let bin = try fakeClaude()
        let good = FakeRunner(out: #"{"result":"{\"blastRadius\":\"large\",\"door\":\"one-way\",\"why\":\"drops a table\",\"evidence\":[]}"}"#)
        var state = RiskState()
        let ok = await runRiskJudge(input: input, changedFiles: files, pick: claudePick, runner: good, makeTempDir: makeDir,
                                    environment: ["CHERRY_RISK_CLAUDE": bin.path], state: &state)
        #expect(ok == .ok(JudgeVerdict(blastRadius: .large, door: .oneWay, why: "drops a table")))

        let bad = FakeRunner(out: #"{"is_error":true}"#)
        var other = RiskState()
        let failed = await runRiskJudge(input: input, changedFiles: files, pick: claudePick, runner: bad, makeTempDir: makeDir,
                                        environment: ["CHERRY_RISK_CLAUDE": bin.path], state: &other)
        #expect(failed.status == "failed")
    }
}
