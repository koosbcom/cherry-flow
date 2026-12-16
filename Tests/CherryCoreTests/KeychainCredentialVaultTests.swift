import Foundation
import Testing
@testable import CherryCore

// Not serialized on purpose: the vault's lock must keep listings whole while the other tests write in parallel.
@Suite struct KeychainCredentialVaultTests {
    @Test("T5 mapeamento de status")
    func statusMapping() {
        #expect(credentialLookup(status: -25300, data: nil) == .notFound)
        #expect(credentialLookup(status: -25293, data: nil) == .failed(status: -25293))
        #expect(credentialLookup(status: 0, data: Data("abc".utf8)) == .value("abc"))
        #expect(credentialLookup(status: 0, data: nil) == .failed(status: credentialDecodeStatus))
        // A leading U+FEFF is part of the value; malformed UTF-8 is still refused.
        #expect(credentialLookup(status: 0, data: Data("\u{FEFF}abc".utf8)) == .value("\u{FEFF}abc"))
        #expect(credentialLookup(status: 0, data: Data([0x61, 0xFF])) == .failed(status: credentialDecodeStatus))
    }

    #if canImport(Security)
    // AGENTS.md "Credentials Keychain": variant (e) passed, so the test process may use the login keychain. Each test
    // uses projects unique to the run and deletes every item it made, then proves it gone with lookup.
    private let vault = KeychainCredentialVault(service: "Cherry Flow credentials test")

    private func project(_ tag: String) -> String { "Test \(tag) \(UUID().uuidString)" }

    /// Deletes every item and checks each one is gone, recording each failure instead of stopping at the first.
    private func cleanUp(_ items: [(String, String)]) {
        for (project, name) in items {
            do { try vault.delete(project: project, name: name) } catch { Issue.record(error, "delete \(name)") }
        }
        for (project, name) in items { #expect(vault.lookup(project: project, name: name) == .notFound, "\(name)") }
    }

    @Test("T1 grava e lê valor livre")
    func savesFreeText() throws {
        let p = project("T1")
        defer { cleanUp([(p, "API_KEY")]) }
        let value = #"senha "com" \barra ção"#
        try vault.save(project: p, name: "API_KEY", value: value)
        #expect(vault.lookup(project: p, name: "API_KEY") == .value(value))
        let bom = "\u{FEFF}" + value
        try vault.save(project: p, name: "API_KEY", value: bom)
        #expect(vault.lookup(project: p, name: "API_KEY") == .value(bom))
    }

    @Test("T2 troca o valor")
    func replacesValue() throws {
        let p = project("T2")
        defer { cleanUp([(p, "TOKEN")]) }
        try vault.save(project: p, name: "TOKEN", value: "first")
        try vault.save(project: p, name: "TOKEN", value: "second")
        #expect(vault.lookup(project: p, name: "TOKEN") == .value("second"))
        #expect(try vault.names(project: p) == ["TOKEN"])
    }

    @Test("T3 apaga")
    func deletes() throws {
        let p = project("T3")
        defer { cleanUp([(p, "TOKEN")]) }
        try vault.save(project: p, name: "TOKEN", value: "x")
        try vault.delete(project: p, name: "TOKEN")
        #expect(vault.lookup(project: p, name: "TOKEN") == .notFound)
        #expect(try vault.names(project: p) == [])
        // Deleting what is gone is not an error.
        try vault.delete(project: p, name: "TOKEN")
    }

    @Test("T4 nomes sem valores e limpeza")
    func namesOnlyForProject() throws {
        // `mark` ends in U+0600, which fuses with the following "/" into one Character.
        let a = project("T4a"), b = project("T4b"), nested = a + "/sub", mark = project("T4c") + "\u{0600}"
        let items = [(a, "ONE"), (a, "TWO"), (b, "THREE"), (nested, "FOUR"), (mark, "FIVE")]
        defer { cleanUp(items) }
        for (p, n) in items { try vault.save(project: p, name: n, value: "v-\(n)") }
        #expect(try vault.names(project: a) == ["ONE", "TWO"])
        #expect(try vault.names(project: b) == ["THREE"])
        #expect(try vault.names(project: nested) == ["FOUR"])
        #expect(try vault.names(project: mark) == ["FIVE"])
    }

    @Test("a name with a slash never reaches another project's item")
    func slashNameStaysInItsProject() throws {
        let shelf = project("Shelf")
        let items = [(shelf + "/Sub", "API_KEY")]
        defer { cleanUp(items) }
        try vault.save(project: shelf + "/Sub", name: "API_KEY", value: "kept")
        #expect(vault.lookup(project: shelf, name: "Sub/API_KEY") == .notFound)
        #expect(throws: CredentialVaultError.invalidName("Sub/API_KEY")) { try vault.delete(project: shelf, name: "Sub/API_KEY") }
        #expect(vault.lookup(project: shelf + "/Sub", name: "API_KEY") == .value("kept"))
    }

    @Test("writes in another project leave a listing whole")
    func listingSurvivesOtherWriters() async throws {
        let listed = project("Listed"), busy = project("Busy")
        let mine = ["A1", "A2", "A3", "A4"]
        let items = mine.map { (listed, $0) } + (0..<4).map { (busy, "B\($0)") }
        defer { cleanUp(items) }
        for n in mine { try vault.save(project: listed, name: n, value: "v") }
        let vault = self.vault
        let lists = try await withThrowingTaskGroup(of: [String]?.self) { group in
            for w in 0..<4 {
                group.addTask {
                    for i in 0..<15 {
                        try vault.save(project: busy, name: "B\(w)", value: "\(i)")
                        try vault.delete(project: busy, name: "B\(w)")
                    }
                    return nil
                }
            }
            for _ in 0..<30 { group.addTask { try vault.names(project: listed) } }
            var lists: [[String]] = []
            for try await list in group { if let list { lists.append(list) } }
            return lists
        }
        #expect(lists.count == 30)
        #expect(lists.allSatisfy { $0 == mine }, "\(lists.filter { $0 != mine })")
    }

    @Test("lock file name stays short and fixed for a long service")
    func lockFileNameForLongService() {
        let long = String(repeating: "s/", count: 500)
        #expect(long.utf8.count == 1000)
        let name = KeychainCredentialVault.lockFileName(service: long)
        #expect(name.utf8.count < 255)
        #expect(!name.contains("/"))
        #expect(name == KeychainCredentialVault.lockFileName(service: long))
        #expect(name != KeychainCredentialVault.lockFileName(service: "Cherry Flow credentials"))
        // FNV-1a 64 of the empty string is its offset basis, so the hash is the standard one.
        #expect(KeychainCredentialVault.lockFileName(service: "") == "cherry-flow-keychain-cbf29ce484222325.lock")
    }

    @Test("a long service name saves, reads and deletes")
    func longServiceRoundTrip() throws {
        let long = KeychainCredentialVault(service: "Cherry Flow credentials test " + String(repeating: "x", count: 300))
        let p = project("Long")
        defer {
            do { try long.delete(project: p, name: "TOKEN") } catch { Issue.record(error, "delete TOKEN") }
            #expect(long.lookup(project: p, name: "TOKEN") == .notFound)
        }
        try long.save(project: p, name: "TOKEN", value: "v")
        #expect(long.lookup(project: p, name: "TOKEN") == .value("v"))
        try long.delete(project: p, name: "TOKEN")
        #expect(long.lookup(project: p, name: "TOKEN") == .notFound)
    }

    @Test("invalid name is refused before the Keychain")
    func invalidName() {
        #expect(throws: CredentialVaultError.invalidName("PATH")) {
            try vault.save(project: project("bad"), name: "PATH", value: "x")
        }
    }
    #endif
}
