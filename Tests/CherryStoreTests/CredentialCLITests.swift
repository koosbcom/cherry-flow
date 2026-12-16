import Foundation
import Testing
import CherryCore
@testable import CherryStore

@Suite struct CredentialCLITests {
    @Test("T5 subcomando set") func set() throws {
        let vault = MemoryCredentialVault()
        let r = runCredentialsCommand(["credentials", "set", "P", "API_TESTE"], stdin: Data("a b \"c\"\n".utf8), vault: vault)
        #expect(r.code == 0)
        #expect(vault.lookup(project: "P", name: "API_TESTE") == .value("a b \"c\""))
        #expect(!r.output.contains("a b"))
    }

    @Test func setKeepsInnerLineBreaksAndDropsOnlyOneFinalNewline() {
        let vault = MemoryCredentialVault()
        _ = runCredentialsCommand(["credentials", "set", "P", "API_TESTE"], stdin: Data(" x\ny \n\n".utf8), vault: vault)
        #expect(vault.lookup(project: "P", name: "API_TESTE") == .value(" x\ny \n"))
    }

    @Test("T6 nome inválido") func invalidName() throws {
        let vault = MemoryCredentialVault()
        let r = runCredentialsCommand(["credentials", "set", "P", "path"], stdin: Data("v".utf8), vault: vault)
        #expect(r.code == 2)
        #expect(try vault.names(project: "P").isEmpty)
    }

    @Test func namesDeleteAndNotFound() throws {
        let vault = MemoryCredentialVault()
        try vault.save(project: "P", name: "A", value: "1")
        try vault.save(project: "P", name: "B", value: "2")
        let names = runCredentialsCommand(["credentials", "names", "P"], stdin: Data(), vault: vault)
        #expect(names.code == 0 && names.output == "A\nB")
        #expect(runCredentialsCommand(["credentials", "delete", "P", "A"], stdin: Data(), vault: vault).code == 0)
        #expect(try vault.names(project: "P") == ["B"])
        #expect(runCredentialsCommand(["credentials", "delete", "P", "A"], stdin: Data(), vault: vault).code == 3)
    }

    @Test func keychainFailureNamesTheStatus() {
        let vault = MemoryCredentialVault()
        vault.failure = -25293
        let r = runCredentialsCommand(["credentials", "set", "P", "API_TESTE"], stdin: Data("hunter2".utf8), vault: vault)
        #expect(r.code == 4)
        #expect(r.output.contains("-25293"))
        #expect(!r.output.contains("hunter2"))
    }

    @Test func wrongUse() {
        let vault = MemoryCredentialVault()
        for args in [["credentials"], ["credentials", "set", "P"], ["credentials", "get", "P", "A"], ["credentials", "names", "P", "X"]] {
            #expect(runCredentialsCommand(args, stdin: Data(), vault: vault).code == 2)
        }
    }

    @Test func appValuesRoundTripExactly() throws {
        let store = MemoryCredentialVault()
        let vault = CLICredentialVault(binary: URL(fileURLWithPath: "/bin/cherry-flow"), runner: CLIForwarder(vault: store))
        for value in ["x", "x\n", "x\n\n", "x\r\n", ""] {
            try vault.save(project: "P", name: "API_TESTE", value: value)
            #expect(store.lookup(project: "P", name: "API_TESTE") == .value(value))
        }
    }

    @Test func wrongUseIsKnownBeforeStdin() {
        #expect(credentialsUsageProblem(["credentials", "set", "P"])?.code == 2)
        #expect(credentialsUsageProblem(["credentials", "set", "P", "path"])?.code == 2)
        #expect(credentialsUsageProblem(["credentials", "set", "P", "API_TESTE", "extra"])?.code == 2)
        #expect(credentialsUsageProblem(["credentials", "set", "P", "API_TESTE"]) == nil)
    }

    @Test func concurrentDeletesGiveOneZeroAndOneThree() throws {
        let lock = FileManager.default.temporaryDirectory.appendingPathComponent("cf-credentials-\(UUID().uuidString).lock").path
        defer { try? FileManager.default.removeItem(atPath: lock) }
        for _ in 0..<50 {
            let vault = SlowDeleteVault()
            try vault.save(project: "P", name: "A", value: "1")
            let codes = CodeBox()
            DispatchQueue.concurrentPerform(iterations: 2) { _ in
                codes.add(runCredentialsCommand(["credentials", "delete", "P", "A"], stdin: Data(), vault: vault, lockPath: lock).code)
            }
            #expect(codes.sorted == [0, 3])
        }
    }
}

/// Hands the CLI's arguments and stdin straight to `runCredentialsCommand`, as the real binary would.
private struct CLIForwarder: InputCommandRunner {
    let vault: CredentialVault
    func run(_ args: [String], input: Data, in dir: URL) -> CommandResult {
        let r = runCredentialsCommand(Array(args.dropFirst()), stdin: input, vault: vault)
        return CommandResult(status: r.code, out: r.code == 0 ? r.output : "", err: r.code == 0 ? "" : r.output)
    }
}

/// A Keychain-like vault: delete of a missing item succeeds, and listing and deleting leave a gap between them.
private final class SlowDeleteVault: CredentialVault, @unchecked Sendable {
    let inner = MemoryCredentialVault()
    func names(project: String) throws -> [String] { let n = try inner.names(project: project); usleep(500); return n }
    func lookup(project: String, name: String) -> CredentialLookup { inner.lookup(project: project, name: name) }
    func save(project: String, name: String, value: String) throws { try inner.save(project: project, name: name, value: value) }
    func delete(project: String, name: String) throws { try inner.delete(project: project, name: name) }
}

private final class CodeBox: @unchecked Sendable {
    private let lock = NSLock()
    private var codes: [Int32] = []
    func add(_ c: Int32) { lock.withLock { codes.append(c) } }
    var sorted: [Int32] { lock.withLock { codes.sorted() } }
}
