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
}
