import Foundation
import Testing
@testable import CherryCore

// Serialized: the login keychain's kSecMatchLimitAll search can return only part of the items while another thread
// adds or deletes in the same service (status 0, too few items), so T2 and T4 would flake if run in parallel.
@Suite(.serialized) struct KeychainCredentialVaultTests {
    @Test("T5 mapeamento de status")
    func statusMapping() {
        #expect(credentialLookup(status: -25300, data: nil) == .notFound)
        #expect(credentialLookup(status: -25293, data: nil) == .failed(status: -25293))
        #expect(credentialLookup(status: 0, data: Data("abc".utf8)) == .value("abc"))
        #expect(credentialLookup(status: 0, data: nil) == .failed(status: credentialDecodeStatus))
    }

    #if canImport(Security)
    // AGENTS.md "Credentials Keychain": variant (e) passed, so the test process may use the login keychain. Each test
    // uses projects unique to the run and deletes every item it made, then proves it gone with lookup.
    private let vault = KeychainCredentialVault(service: "Cherry Flow credentials test")

    private func project(_ tag: String) -> String { "Test \(tag) \(UUID().uuidString)" }

    private func cleanUp(_ items: [(String, String)]) throws {
        for (project, name) in items { try vault.delete(project: project, name: name) }
        for (project, name) in items { #expect(vault.lookup(project: project, name: name) == .notFound) }
    }

    @Test("T1 grava e lê valor livre")
    func savesFreeText() throws {
        let p = project("T1")
        defer { try? cleanUp([(p, "API_KEY")]) }
        let value = #"senha "com" \barra ção"#
        try vault.save(project: p, name: "API_KEY", value: value)
        #expect(vault.lookup(project: p, name: "API_KEY") == .value(value))
        try cleanUp([(p, "API_KEY")])
    }

    @Test("T2 troca o valor")
    func replacesValue() throws {
        let p = project("T2")
        defer { try? cleanUp([(p, "TOKEN")]) }
        try vault.save(project: p, name: "TOKEN", value: "first")
        try vault.save(project: p, name: "TOKEN", value: "second")
        #expect(vault.lookup(project: p, name: "TOKEN") == .value("second"))
        #expect(try vault.names(project: p) == ["TOKEN"])
        try cleanUp([(p, "TOKEN")])
    }

    @Test("T3 apaga")
    func deletes() throws {
        let p = project("T3")
        defer { try? cleanUp([(p, "TOKEN")]) }
        try vault.save(project: p, name: "TOKEN", value: "x")
        try vault.delete(project: p, name: "TOKEN")
        #expect(vault.lookup(project: p, name: "TOKEN") == .notFound)
        #expect(try vault.names(project: p) == [])
        // Deleting what is gone is not an error.
        try vault.delete(project: p, name: "TOKEN")
    }

    @Test("T4 nomes sem valores e limpeza")
    func namesOnlyForProject() throws {
        let a = project("T4a"), b = project("T4b"), nested = a + "/sub"
        let items = [(a, "ONE"), (a, "TWO"), (b, "THREE"), (nested, "FOUR")]
        defer { try? cleanUp(items) }
        for (p, n) in items { try vault.save(project: p, name: n, value: "v-\(n)") }
        #expect(try vault.names(project: a) == ["ONE", "TWO"])
        #expect(try vault.names(project: b) == ["THREE"])
        #expect(try vault.names(project: nested) == ["FOUR"])
        try cleanUp(items)
    }

    @Test("invalid name is refused before the Keychain")
    func invalidName() {
        #expect(throws: CredentialVaultError.invalidName("PATH")) {
            try vault.save(project: project("bad"), name: "PATH", value: "x")
        }
    }
    #endif
}
