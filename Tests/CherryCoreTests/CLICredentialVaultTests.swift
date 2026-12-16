import Foundation
import Testing
@testable import CherryCore

/// Records every call and answers with a fixed result.
final class RecordingInputRunner: InputCommandRunner, @unchecked Sendable {
    private let lock = NSLock()
    private var _calls: [(args: [String], input: Data)] = []
    var reply: CommandResult
    init(_ reply: CommandResult = CommandResult(status: 0, out: "", err: "")) { self.reply = reply }
    var calls: [(args: [String], input: Data)] { lock.withLock { _calls } }
    func run(_ args: [String], input: Data, in dir: URL) -> CommandResult {
        lock.withLock { _calls.append((args, input)) }
        return reply
    }
}

@Suite struct CLICredentialVaultTests {
    let binary = URL(fileURLWithPath: "/Applications/Cherry Flow.app/Contents/MacOS/cherry-flow")

    @Test("T1 valor nunca em argv") func valueNeverInArgv() throws {
        let runner = RecordingInputRunner(), value = "s3cr3t value\nline two"
        try CLICredentialVault(binary: binary, runner: runner).save(project: "P", name: "API_TESTE", value: value)
        #expect(runner.calls.count == 1)
        #expect(runner.calls[0].args == [binary.path, "credentials", "set", "P", "API_TESTE"])
        #expect(!runner.calls[0].args.contains { $0.contains("s3cr3t") })
        #expect(runner.calls[0].input == Data((value + "\n").utf8))
    }

    @Test("T2 names") func names() throws {
        let runner = RecordingInputRunner(CommandResult(status: 0, out: "A\nB\n", err: ""))
        #expect(try CLICredentialVault(binary: binary, runner: runner).names(project: "P") == ["A", "B"])
        #expect(runner.calls[0].args == [binary.path, "credentials", "names", "P"])
        #expect(runner.calls[0].input.isEmpty)
    }

    @Test("T3 troca e apaga") func replaceAndDelete() throws {
        let runner = RecordingInputRunner()
        let vault = CLICredentialVault(binary: binary, runner: runner)
        try vault.save(project: "P", name: "API_TESTE", value: "one")
        try vault.save(project: "P", name: "API_TESTE", value: "two")
        try vault.delete(project: "P", name: "API_TESTE")
        runner.reply = CommandResult(status: 3, out: "", err: "No credential API_TESTE in P.")
        try vault.delete(project: "P", name: "API_TESTE")
        #expect(runner.calls.map(\.args) == [
            [binary.path, "credentials", "set", "P", "API_TESTE"],
            [binary.path, "credentials", "set", "P", "API_TESTE"],
            [binary.path, "credentials", "delete", "P", "API_TESTE"],
            [binary.path, "credentials", "delete", "P", "API_TESTE"],
        ])
        #expect(runner.calls.map(\.input) == [Data("one\n".utf8), Data("two\n".utf8), Data(), Data()])
    }

    @Test("T4 falha da CLI") func cliFailure() {
        let runner = RecordingInputRunner(CommandResult(status: 4, out: "", err: "The Keychain failed with status -25293."))
        let vault = CLICredentialVault(binary: binary, runner: runner)
        do {
            try vault.save(project: "P", name: "API_TESTE", value: "hunter2")
            Issue.record("save should fail")
        } catch {
            #expect(error as? CredentialVaultError == .failed(status: -25293))
            #expect(!"\(error)".contains("hunter2"))
        }
        #expect(throws: CredentialVaultError.failed(status: -25293)) { try vault.names(project: "P") }
        #expect(throws: CredentialVaultError.failed(status: -25293)) { try vault.delete(project: "P", name: "API_TESTE") }
    }

    @Test func lookupIsNotForTheApp() {
        let runner = RecordingInputRunner()
        #expect(CLICredentialVault(binary: binary, runner: runner).lookup(project: "P", name: "API_TESTE") == .failed(status: -25308))
        #expect(runner.calls.isEmpty)
    }

    @Test("T7 ProcessInputRunner") func processInputRunner() {
        let r = ProcessInputRunner().run(["/bin/cat"], input: Data("xyz".utf8), in: FileManager.default.temporaryDirectory)
        #expect(r.status == 0)
        #expect(r.out == "xyz")
    }

    @Test func processInputRunnerKeepsArgumentBytes() {
        let r = ProcessInputRunner().run(["/usr/bin/printf", "%s", "Caf\u{E9}"], input: Data(), in: FileManager.default.temporaryDirectory)
        #expect(r.status == 0)
        #expect(Array(r.out.unicodeScalars) == Array("Caf\u{E9}".unicodeScalars))
    }

    @Test func processInputRunnerRefusesNUL() {
        let r = ProcessInputRunner().run(["/bin/echo", "a\u{0}b"], input: Data(), in: FileManager.default.temporaryDirectory)
        #expect(r.status == 126)
        #expect(r.out.isEmpty)
    }

    @Test func processInputRunnerSurvivesAChildThatClosesStdin() {
        let input = Data(repeating: 0x61, count: 4 << 20)
        let r = ProcessInputRunner().run(["/bin/sh", "-c", "exec 0<&-; echo done"], input: input, in: FileManager.default.temporaryDirectory)
        #expect(r.status == 0)
        #expect(r.out == "done\n")
    }

    @Test func processInputRunnerReadsRelativePathEntriesFromItsFolder() {
        let bin = URL(fileURLWithPath: "/bin")
        let r = ProcessInputRunner(environment: ["PATH": "."]).run(["cat"], input: Data("xyz".utf8), in: bin)
        #expect(r.status == 0)
        #expect(r.out == "xyz")
        for searchPath in [".", "", ":"] {
            #expect(ProcessInputRunner.executablePath("cat", searchPath: searchPath, in: bin) == "/bin/./cat" || ProcessInputRunner.executablePath("cat", searchPath: searchPath, in: bin) == "/bin/cat")
        }
    }
}
