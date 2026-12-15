import Foundation
import Testing
@testable import CherryCore

@Suite struct CredentialsTests {
    private let project = "Acme Shop"

    private func desc(_ needs: String?) -> String {
        var lines = ["Topic: Payments", "Type: build", "Repo: example/acme-shop · Path: `src/`"]
        if let needs { lines.append("Needs access: \(needs)") }
        lines += ["", "## Goal", "Something."]
        return lines.joined(separator: "\n")
    }

    private func vault(_ values: [String: String]) throws -> MemoryCredentialVault {
        let v = MemoryCredentialVault()
        for (name, value) in values { try v.save(project: project, name: name, value: value) }
        return v
    }

    private func tempHome() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("credentials-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("T1 nome válido e nomes recusados") func names() {
        #expect(credentialNameProblem("API_TESTE") == nil)
        #expect(credentialNameProblem("X") == nil)
        #expect(credentialNameProblem("A" + String(repeating: "B", count: 63)) == nil)
        for bad in ["api_teste", "1X", "PATH", "DYLD_X", "API TESTE", "A" + String(repeating: "B", count: 64), "", "HOME", "LD_PRELOAD", "CHERRY_FLOW_TOKEN", "TMPDIR"] {
            #expect(credentialNameProblem(bad) != nil, "\(bad)")
        }
    }

    @Test("T1 the refusal is English and goes through coreText") func nameMessages() {
        #expect(credentialNameProblem("PATH")?.contains("PATH") == true)
        let translated = withCoreText({ key, table in table == "Credentials" ? "<\(key)>" : key }) { credentialNameProblem("api") }
        #expect(translated?.hasPrefix("<") == true)
    }

    @Test("T2 Needs access com nomes soltos") func needs() {
        #expect(credentialNeeds(desc: desc("API_TESTE, aws profile `hml`, Keychain `x`, OUTRA")) == ["API_TESTE", "OUTRA"])
        #expect(credentialNeeds(desc: desc("none")) == [])
        #expect(credentialNeeds(desc: desc(nil)) == [])
        #expect(credentialNeeds(desc: desc("OUTRA, API_TESTE, OUTRA, lowercase, PATH")) == ["OUTRA", "API_TESTE"])
        #expect(credentialNeeds(desc: desc("None")) == [])
    }

    @Test("T2 F2 names that look like the legacy words are still names") func legacyLookalikes() {
        #expect(credentialNeeds(desc: desc("KEYCHAIN_API, NONE, AWS_PROFILE_KEY")) == ["KEYCHAIN_API", "NONE", "AWS_PROFILE_KEY"])
        #expect(credentialNeeds(desc: desc("none, Keychain `x`, KEYCHAIN_API")) == ["KEYCHAIN_API"])
    }

    @Test("T2 F3 a comma inside a backticked legacy item does not split it") func backtickedComma() {
        #expect(credentialNeeds(desc: desc("Keychain `a, HIDDEN, b`, aws profile `p, OTHER, q`, API_TESTE")) == ["API_TESTE"])
        #expect(credentialNeeds(desc: desc("aws profile `hml`,OUTRA")) == ["OUTRA"])
        // A combining mark right after the opening backtick joins it into one Character; the split works on scalars.
        #expect(credentialNeeds(desc: desc("Keychain `\u{301}a, HIDDEN, b`, API_TESTE")) == ["API_TESTE"])
        #expect(credentialNeeds(desc: desc("aws profile `\u{301}p`, OUTRA")) == ["OUTRA"])
    }

    @Test("T3 card que não pediu não recebe") func notAsked() throws {
        let v = try vault(["API_TESTE": "secret-1"])
        #expect(credentialGrant(project: project, list: "Doing", desc: desc("none"), vault: v) == .granted([:]))
        #expect(credentialGrant(project: project, list: "Doing", desc: desc(nil), vault: v) == .granted([:]))
        #expect(credentialGrant(project: project, list: "Doing", desc: desc("aws profile `hml`"), vault: v) == .granted([:]))
    }

    @Test("T4 card que pediu recebe só o que pediu") func onlyAsked() throws {
        let v = try vault(["API_TESTE": "secret-1", "OUTRA": "secret-2"])
        #expect(credentialGrant(project: project, list: "Doing", desc: desc("API_TESTE"), vault: v) == .granted(["API_TESTE": "secret-1"]))
        // Another project's vault entry with the same name is not this card's.
        let other = MemoryCredentialVault()
        try other.save(project: "Other Shop", name: "API_TESTE", value: "elsewhere")
        #expect(credentialGrant(project: project, list: "Doing", desc: desc("API_TESTE"), vault: other) == .missing(["API_TESTE"]))
    }

    @Test("T5 falta cadastrar") func missing() throws {
        let v = try vault(["OUTRA": "secret-2"])
        #expect(credentialGrant(project: project, list: "Doing", desc: desc("API_TESTE, OUTRA"), vault: v) == .missing(["API_TESTE"]))
    }

    @Test("T6 Keychain falhou não é ausente") func keychainFailed() throws {
        let v = try vault(["OUTRA": "secret-2"])
        v.failure = -25293
        let grant = credentialGrant(project: project, list: "Doing", desc: desc("API_TESTE, OUTRA"), vault: v)
        #expect(grant == .keychainFailed(name: "API_TESTE", status: -25293))
        #expect(v.lookup(project: project, name: "OUTRA") == .failed(status: -25293))
        #expect(throws: CredentialVaultError.failed(status: -25293)) { try v.names(project: project) }
    }

    @Test("T6 a failure after a missing name still wins") func failureWins() throws {
        let v = FailingOn(name: "SECOND", status: -25293)
        #expect(credentialGrant(project: project, list: "Doing", desc: desc("FIRST, SECOND"), vault: v) == .keychainFailed(name: "SECOND", status: -25293))
    }

    @Test("T7 fora de Doing") func outsideDoing() throws {
        let v = try vault(["API_TESTE": "secret-1"])
        #expect(credentialGrant(project: project, list: "To Do", desc: desc("API_TESTE"), vault: v) == .notBuilding(list: "To Do"))
        for list in ["Ready", "Verifying", "Needs you", "Needs Sergio", "Done", "Backlog", "Discarded", "doing", ""] {
            #expect(credentialGrant(project: project, list: list, desc: desc("API_TESTE"), vault: v) == .notBuilding(list: list))
        }
        #expect(v.lookups.isEmpty)
    }

    @Test("T7 Building and the old Doing both reach the vault lookup") func buildingAndDoing() throws {
        for list in ["Building", "Doing"] {
            let v = try vault(["API_TESTE": "secret-1"])
            #expect(credentialGrant(project: project, list: list, desc: desc("API_TESTE"), vault: v) == .granted(["API_TESTE": "secret-1"]))
            #expect(v.lookups == ["API_TESTE"])
        }
    }

    @Test("T8 índice só de nomes") func index() throws {
        let home = try tempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let v = try vault(["API_TESTE": "value-that-must-not-leak", "OUTRA": "another-hidden-value"])
        let index = CredentialIndex(url: credentialIndexURL(home: home))
        try index.sync(project: project, vault: v)
        let text = try String(contentsOf: index.url, encoding: .utf8)
        #expect(!text.contains("value-that-must-not-leak"))
        #expect(!text.contains("another-hidden-value"))
        let json = try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: [String]])
        #expect(json == [project: ["API_TESTE", "OUTRA"]])
        #expect(try index.names(project: project) == ["API_TESTE", "OUTRA"])
        #expect(try index.missing(project: project, desc: desc("API_TESTE, NOVA, aws profile `hml`")) == ["NOVA"])
        #expect(try index.missing(project: "Other Shop", desc: desc("API_TESTE")) == ["API_TESTE"])

        // Another project keeps its own names; an empty list drops the project.
        try index.save(project: "Other Shop", names: ["ZETA", "ALFA", "ZETA", "bad name"])
        #expect(try index.load() == [project: ["API_TESTE", "OUTRA"], "Other Shop": ["ALFA", "ZETA"]])
        try index.save(project: "Other Shop", names: [])
        #expect(try index.load() == [project: ["API_TESTE", "OUTRA"]])
    }

    @Test("T8 a missing index file reads as empty, and a failing vault leaves it untouched") func indexEdges() throws {
        let home = try tempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let index = CredentialIndex(url: credentialIndexURL(home: home))
        #expect(try index.load() == [:])
        #expect(try index.missing(project: project, desc: desc("API_TESTE")) == ["API_TESTE"])
        let v = try vault(["API_TESTE": "secret-1"])
        try index.sync(project: project, vault: v)
        v.failure = -25293
        #expect(throws: CredentialVaultError.failed(status: -25293)) { try index.sync(project: project, vault: v) }
        #expect(try index.names(project: project) == ["API_TESTE"])
    }

    @Test("T8 F4 concurrent saves for different projects all land") func concurrentSaves() async throws {
        let home = try tempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let index = CredentialIndex(url: credentialIndexURL(home: home))
        try await withThrowingTaskGroup(of: Void.self) { group in
            for i in 0..<32 { group.addTask { try index.save(project: "P\(i)", names: ["NAME_\(i)"]) } }
            try await group.waitForAll()
        }
        let all = try index.load()
        #expect(all.count == 32)
        #expect(all["P7"] == ["NAME_7"])
    }

    @Test("T8 the memory vault creates, replaces and deletes") func memoryVault() throws {
        let v = MemoryCredentialVault()
        try v.save(project: project, name: "API_TESTE", value: "one")
        try v.save(project: project, name: "API_TESTE", value: "two")
        #expect(v.lookup(project: project, name: "API_TESTE") == .value("two"))
        #expect(try v.names(project: project) == ["API_TESTE"])
        try v.delete(project: project, name: "API_TESTE")
        #expect(v.lookup(project: project, name: "API_TESTE") == .notFound)
        #expect(throws: CredentialVaultError.self) { try v.save(project: project, name: "PATH", value: "x") }
    }

    @Test("T9 caminho padrão") func defaultPath() {
        #expect(credentialIndexURL(home: URL(fileURLWithPath: "/tmp/h")).path == "/tmp/h/Library/Application Support/Cherry Flow/credential-names.json")
    }

    @Test("refusals are machine-read English") func refusals() throws {
        let file = packageRoot.appendingPathComponent("Tests/CherryCoreTests/Fixtures/machine-read/Credentials.txt")
        #expect(parseMachineRead(try String(contentsOf: file, encoding: .utf8)).missingReason == [])
        let bare = untranslatedSentences(in: try sourceLines("Sources/CherryCore/Credentials.swift"), allow: "Credentials")
        #expect(bare == [], "\(bare)")
        #expect(CredentialGrant.granted([:]).refusal == nil)
        #expect(CredentialGrant.missing(["A", "B"]).refusal == "Credentials not saved for this project: A, B.")
        #expect(CredentialGrant.keychainFailed(name: "A", status: -25293).refusal == "Keychain failed reading A (status -25293). Nothing runs until it works again.")
        #expect(CredentialGrant.notBuilding(list: "To Do").refusal == "Credentials go only to a card in Building; this one is in To Do.")
    }

    @Test("Credentials.swift imports neither Security nor AppKit") func imports() throws {
        let lines = try sourceLines("Sources/CherryCore/Credentials.swift")
        #expect(!lines.contains { $0.hasPrefix("import Security") || $0.hasPrefix("import AppKit") })
    }
}

/// Looks every name up, failing on one: proves a later failure is not hidden by an earlier missing name.
private struct FailingOn: CredentialVault {
    let name: String, status: Int32
    func names(project: String) throws -> [String] { [] }
    func lookup(project: String, name: String) -> CredentialLookup { name == self.name ? .failed(status: status) : .notFound }
    func save(project: String, name: String, value: String) throws {}
    func delete(project: String, name: String) throws {}
}
