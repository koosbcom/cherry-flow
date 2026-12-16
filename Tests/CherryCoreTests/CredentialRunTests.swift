import Foundation
import Testing
@testable import CherryCore

// CF-305: `cherry-flow run` gives a command only the credentials its card asked for and masks them in its output.
// Every sample is invented.

/// Records what it was asked to run and returns `code`; runs nothing.
final class RecordingSpawner: MaskedSpawner, @unchecked Sendable {
    private let lock = NSLock()
    private var _calls: [(args: [String], env: [String: String])] = []
    let code: Int32
    init(code: Int32 = 0) { self.code = code }
    var calls: [(args: [String], env: [String: String])] { lock.withLock { _calls } }
    func spawn(_ args: [String], env: [String: String], secrets: [String], stdout: @escaping (Data) -> Void, stderr: @escaping (Data) -> Void) -> Int32 {
        lock.withLock { _calls.append((args, env)) }
        return code
    }
}

@Suite struct CredentialRunTests {
    private let project = "Acme Shop"
    private let value = "s3cr3t-Valor-42"

    private func desc(_ needs: String?) -> String {
        var lines = ["Topic: Payments", "Type: build", "Repo: example/acme-shop · Path: `src/`"]
        if let needs { lines.append("Needs access: \(needs)") }
        lines += ["", "## Goal", "Something."]
        return lines.joined(separator: "\n")
    }

    private func index(_ names: [String: [String]]) throws -> CredentialIndex {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cf305-\(UUID().uuidString)")
        let index = CredentialIndex(url: credentialIndexURL(home: dir))
        for (project, list) in names { try index.save(project: project, names: list) }
        return index
    }

    private var base: [String: String] { ["PATH": ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin"] }

    /// Plans and, when allowed, runs `script` with `sh -c` through the real spawner.
    private func run(_ script: String, needs: String? = "API_TESTE", list: String = "Doing", vault: MemoryCredentialVault, index: CredentialIndex,
                     baseEnv: [String: String]? = nil) -> (code: Int32, out: String, err: String) {
        switch credentialRunPlan(card: desc(needs), list: list, project: project, vault: vault, index: index, baseEnv: baseEnv ?? base) {
        case .refuse(let code, let message): return (code, "", message)
        case .run(let env, let secrets):
            let box = Box()
            let code = ProcessMaskedSpawner().spawn(["sh", "-c", script], env: env, secrets: secrets,
                                                     stdout: { box.add($0, err: false) }, stderr: { box.add($0, err: true) })
            return (code, box.out, box.err)
        }
    }

    private func vault(_ values: [String: String]) throws -> MemoryCredentialVault {
        let v = MemoryCredentialVault()
        for (name, value) in values { try v.save(project: project, name: name, value: value) }
        return v
    }

    @Test("T1 comando usa a credencial") func commandGetsValue() throws {
        let r = run("test \"$API_TESTE\" = \"\(value)\"", vault: try vault(["API_TESTE": value]), index: try index([project: ["API_TESTE"]]))
        #expect(r.code == 0)
    }

    @Test("T2 imprimir mostra ••••") func printingIsMasked() throws {
        let r = run(#"echo "$API_TESTE"; echo "{\"t\":\"$API_TESTE\"}" >&2"#, vault: try vault(["API_TESTE": value]), index: try index([project: ["API_TESTE"]]))
        #expect(r.code == 0)
        #expect(r.out == "••••\n")
        #expect(r.err == "{\"t\":\"••••\"}\n")
        #expect(!r.out.contains(value) && !r.err.contains(value))
    }

    @Test("T2 the exit code is the child's") func exitCode() throws {
        let r = run("exit 5", vault: try vault(["API_TESTE": value]), index: try index([:]))
        #expect(r.code == 5)
    }

    @Test("T3 card sem Needs access não recebe") func noNeedsNoValue() throws {
        let r = run(#"test -z "${API_TESTE+x}""#, needs: nil, vault: try vault(["API_TESTE": value]), index: try index([project: ["API_TESTE"]]),
                    baseEnv: base.merging(["API_TESTE": "velho"]) { $1 })
        #expect(r.code == 0)
    }

    @Test("T4 outra credencial do projeto não vaza") func otherNameStaysOut() throws {
        let v = try vault(["API_TESTE": value, "OUTRA": "outro-valor-99"])
        let idx = try index([project: ["API_TESTE", "OUTRA"], "Other Shop": ["DE_OUTRO"]])
        let env = base.merging(["OUTRA": "outro-valor-99", "DE_OUTRO": "x", "KEEP_ME": "1"]) { $1 }
        let r = run(#"test -z "${OUTRA+x}" && test -z "${DE_OUTRO+x}" && test "$KEEP_ME" = 1 && test -n "$API_TESTE""#, vault: v, index: idx, baseEnv: env)
        #expect(r.code == 0)
        guard case .run(let planned, let secrets) = credentialRunPlan(card: desc("API_TESTE"), list: "Doing", project: project, vault: v, index: idx, baseEnv: env) else {
            Issue.record("expected a run"); return
        }
        #expect(planned["OUTRA"] == nil && planned["API_TESTE"] == value && secrets == [value])
    }

    @Test("T5 valor novo no próximo comando") func newValueNextCommand() throws {
        let v = try vault(["API_TESTE": value]), idx = try index([project: ["API_TESTE"]])
        #expect(run("test \"$API_TESTE\" = \"\(value)\"", vault: v, index: idx).code == 0)
        try v.save(project: project, name: "API_TESTE", value: "novo-valor-77")
        #expect(run(#"test "$API_TESTE" = "novo-valor-77""#, vault: v, index: idx).code == 0)
    }

    @Test("T6 não cadastrada") func notSaved() throws {
        let spawner = RecordingSpawner()
        let r = plan(needs: "API_TESTE", vault: MemoryCredentialVault(), spawner: spawner)
        #expect(r.code == 3)
        #expect(r.message == "Credential API_TESTE is not saved for project Acme Shop yet. The card waits for access.")
        #expect(spawner.calls.isEmpty)
    }

    @Test("T7 Keychain falhou") func keychainFailed() throws {
        let v = try vault(["API_TESTE": value])
        v.failure = -25293
        let spawner = RecordingSpawner()
        let r = plan(needs: "API_TESTE", vault: v, spawner: spawner)
        #expect(r.code == 4)
        #expect(r.message == "Keychain failed reading API_TESTE (status -25293). Nothing ran.")
        #expect(!r.message.contains("not saved") && !r.message.contains(value))
        #expect(spawner.calls.isEmpty)
    }

    @Test("T8 fora de Doing") func notDoing() throws {
        let v = try vault(["API_TESTE": value])
        let spawner = RecordingSpawner()
        let r = plan(needs: "API_TESTE", list: "To Do", vault: v, spawner: spawner)
        #expect(r.code == 3)
        #expect(r.message == "Credentials go only to a card in Doing; this one is in To Do. Nothing ran.")
        #expect(spawner.calls.isEmpty && v.lookups.isEmpty)
    }

    @Test("an unreadable names index runs nothing") func brokenIndex() throws {
        let idx = try index([:])
        try FileManager.default.createDirectory(at: idx.url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: idx.url)
        let r = credentialRunPlan(card: desc("API_TESTE"), list: "Doing", project: project, vault: try vault(["API_TESTE": value]), index: idx, baseEnv: base)
        #expect(r == .refuse(code: 4, message: "Could not read the credential names index. Nothing ran."))
    }

    @Test("a program that does not exist fails without the value") func missingProgram() throws {
        let box = Box()
        let code = ProcessMaskedSpawner().spawn(["no-such-program-cf305"], env: base, secrets: [value],
                                                 stdout: { box.add($0, err: false) }, stderr: { box.add($0, err: true) })
        #expect(code != 0)
        #expect(!box.err.contains(value))
    }

    @Test("refusals are machine-read English") func refusals() throws {
        let file = packageRoot.appendingPathComponent("Tests/CherryCoreTests/Fixtures/machine-read/CredentialRun.txt")
        #expect(parseMachineRead(try String(contentsOf: file, encoding: .utf8)).missingReason == [])
        for source in ["Sources/CherryCore/CredentialRun.swift", "Sources/CherryStore/CredentialRunCLI.swift"] {
            let bare = untranslatedSentences(in: try sourceLines(source), allow: "CredentialRun")
            #expect(bare == [], "\(source): \(bare)")
        }
    }

    /// Plans, then calls `spawner` only when the plan allows a run, as the CLI does.
    private func plan(needs: String?, list: String = "Doing", vault: MemoryCredentialVault, spawner: RecordingSpawner) -> (code: Int32, message: String) {
        let idx = (try? index([:]))!
        switch credentialRunPlan(card: desc(needs), list: list, project: project, vault: vault, index: idx, baseEnv: base) {
        case .refuse(let code, let message): return (code, message)
        case .run(let env, let secrets): return (spawner.spawn(["true"], env: env, secrets: secrets, stdout: { _ in }, stderr: { _ in }), "")
        }
    }
}

/// Collects a command's output from the spawner's callbacks.
private final class Box: @unchecked Sendable {
    private let lock = NSLock()
    private var o = Data(), e = Data()
    func add(_ d: Data, err: Bool) { lock.withLock { if err { e.append(d) } else { o.append(d) } } }
    var out: String { lock.withLock { String(decoding: o, as: UTF8.self) } }
    var err: String { lock.withLock { String(decoding: e, as: UTF8.self) } }
}
