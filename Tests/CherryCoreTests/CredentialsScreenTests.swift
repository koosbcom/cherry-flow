import Foundation
import Testing
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif
@testable import CherryCore

// CF-307: the per-project credentials screen. Names only on screen and in the index; the value goes to the vault and the
// draft is cleared after every action, failures included.
@Suite struct CredentialsScreenTests {
    private let project = "Acme Shop"
    private let secret = "s3cret-value-that-must-not-leak"

    private func tempHome() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("credentials-screen-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func screen(_ vault: MemoryCredentialVault, home: URL) -> CredentialsScreen {
        CredentialsScreen(project: project, vault: vault, index: CredentialIndex(url: credentialIndexURL(home: home)))
    }

    private func indexText(_ home: URL) throws -> String {
        try String(contentsOf: credentialIndexURL(home: home), encoding: .utf8)
    }

    /// Everything a log, a crash report or a debugger could print about the screen.
    private func printed(_ s: CredentialsScreen) -> [String] {
        var dumped = ""
        dump(s, to: &dumped)
        return [String(describing: s), String(reflecting: s), "\(s)", dumped]
    }

    @Test("T1 cadastrar") func add() throws {
        let home = try tempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let vault = MemoryCredentialVault()
        var s = screen(vault, home: home)
        s.load()
        #expect(s.rows == [])
        #expect(s.problem == nil)

        s.draftName = "API_TESTE"
        s.draftValue = secret
        // The draft never shows in what the screen prints, even before it is saved.
        for text in printed(s) { #expect(!text.contains(secret), "\(text)") }
        s.add()
        #expect(s.problem == nil)
        #expect(s.rows == ["API_TESTE"])
        #expect(vault.lookup(project: project, name: "API_TESTE") == .value(secret))
        #expect(s.draftValue == "")
        #expect(s.draftName == "")
        for text in printed(s) { #expect(!text.contains(secret), "\(text)") }
        let text = try indexText(home)
        #expect(!text.contains(secret))
        #expect(try CredentialIndex(url: credentialIndexURL(home: home)).names(project: project) == ["API_TESTE"])
    }

    @Test("T2 trocar") func replace() throws {
        let home = try tempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let vault = MemoryCredentialVault()
        try vault.save(project: project, name: "API_TESTE", value: "old-value")
        var s = screen(vault, home: home)
        s.load()
        #expect(s.rows == ["API_TESTE"])
        s.draftValue = secret
        s.replace(name: "API_TESTE")
        #expect(s.problem == nil)
        #expect(s.rows == ["API_TESTE"])
        #expect(vault.lookup(project: project, name: "API_TESTE") == .value(secret))
        #expect(s.draftValue == "")
        #expect(!(try indexText(home)).contains(secret))
        for text in printed(s) { #expect(!text.contains(secret)) }
    }

    @Test("T2 trocar with an empty value saves nothing") func replaceEmpty() throws {
        let home = try tempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let vault = MemoryCredentialVault()
        try vault.save(project: project, name: "API_TESTE", value: "old-value")
        var s = screen(vault, home: home)
        s.load()
        s.draftValue = ""
        s.replace(name: "API_TESTE")
        #expect(s.problem != nil)
        #expect(vault.lookup(project: project, name: "API_TESTE") == .value("old-value"))
    }

    @Test("T3 apagar") func delete() throws {
        let home = try tempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let vault = MemoryCredentialVault()
        try vault.save(project: project, name: "API_TESTE", value: secret)
        try vault.save(project: project, name: "OUTRA", value: "other")
        var s = screen(vault, home: home)
        s.load()
        #expect(s.rows == ["API_TESTE", "OUTRA"])
        #expect(try CredentialIndex(url: credentialIndexURL(home: home)).names(project: project) == ["API_TESTE", "OUTRA"])
        s.draftValue = "typed-and-left"
        s.delete(name: "API_TESTE")
        #expect(s.problem == nil)
        #expect(s.rows == ["OUTRA"])
        #expect(vault.lookup(project: project, name: "API_TESTE") == .notFound)
        #expect(try CredentialIndex(url: credentialIndexURL(home: home)).names(project: project) == ["OUTRA"])
        #expect(s.draftValue == "")
    }

    @Test("T4 Keychain falhou") func keychainFailed() throws {
        let home = try tempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let vault = MemoryCredentialVault()
        try vault.save(project: project, name: "API_TESTE", value: "old-value")
        var s = screen(vault, home: home)
        s.load()
        let indexBefore = try indexText(home)
        vault.failure = -25293

        s.draftName = "NOVA"
        s.draftValue = secret
        s.add()
        #expect(s.problem?.contains("-25293") == true)
        #expect(s.problem?.contains(secret) == false)
        #expect(s.rows == ["API_TESTE"])
        #expect(s.draftValue == "")
        #expect(try indexText(home) == indexBefore)

        s.draftValue = secret
        s.replace(name: "API_TESTE")
        #expect(s.problem?.contains("-25293") == true)
        #expect(s.rows == ["API_TESTE"])
        #expect(s.draftValue == "")
        #expect(try indexText(home) == indexBefore)

        s.delete(name: "API_TESTE")
        #expect(s.problem?.contains("-25293") == true)
        #expect(s.rows == ["API_TESTE"])
        #expect(try indexText(home) == indexBefore)

        // Reading the names fails too: the list is not emptied as if nothing were saved, and the index is not rewritten.
        var fresh = screen(vault, home: home)
        fresh.load()
        #expect(fresh.problem?.contains("-25293") == true)
        #expect(fresh.rows == ["API_TESTE"])
        #expect(fresh.keychainFailed)
        #expect(try indexText(home) == indexBefore)

        vault.failure = nil
        #expect(vault.lookup(project: project, name: "API_TESTE") == .value("old-value"))
        #expect(vault.lookup(project: project, name: "NOVA") == .notFound)
    }

    @Test("T5 nome inválido e repetido") func invalidAndRepeated() throws {
        let home = try tempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let vault = MemoryCredentialVault()
        try vault.save(project: project, name: "API_TESTE", value: "old-value")
        var s = screen(vault, home: home)
        s.load()
        let indexBefore = try indexText(home)

        for bad in ["api_teste", "PATH", "DYLD_X", "", "1X"] {
            s.draftName = bad
            s.draftValue = secret
            s.add()
            #expect(s.problem != nil, "\(bad)")
            #expect(s.problem?.contains(secret) == false)
            #expect(s.draftValue == "")
        }
        s.draftName = "PATH"
        s.draftValue = secret
        s.add()
        #expect(s.problem == credentialNameProblem("PATH"))

        s.draftName = "API_TESTE"
        s.draftValue = secret
        s.add()
        #expect(s.problem?.contains("API_TESTE") == true)
        #expect(s.draftValue == "")
        #expect(vault.lookup(project: project, name: "API_TESTE") == .value("old-value"))

        // An empty value is refused too: nothing to save.
        s.draftName = "NOVA"
        s.draftValue = ""
        s.add()
        #expect(s.problem != nil)

        #expect(s.rows == ["API_TESTE"])
        #expect(try vault.names(project: project) == ["API_TESTE"])
        #expect(try indexText(home) == indexBefore)
    }

    @Test("T5 the screen's messages go through coreText in the Credentials table") func messagesTranslate() throws {
        let home = try tempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let vault = MemoryCredentialVault()
        try vault.save(project: project, name: "API_TESTE", value: "old-value")
        var s = screen(vault, home: home)
        s.load()
        withCoreText({ key, table in table == "Credentials" ? "<\(key)>" : key }) {
            s.draftName = "API_TESTE"
            s.draftValue = secret
            s.add()
        }
        #expect(s.problem?.hasPrefix("<") == true)
    }

    @Test("F1 add never overwrites a name the vault holds, even when the list came from an empty index") func addChecksVault() throws {
        let home = try tempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let vault = MemoryCredentialVault()
        try vault.save(project: project, name: "API_TESTE", value: "old-value")
        vault.failure = -25293
        var s = screen(vault, home: home)
        s.load()
        #expect(s.rows == [])
        #expect(s.keychainFailed)

        // Still failing: the names cannot be read, so nothing is written and the status shows.
        s.draftName = "API_TESTE"
        s.draftValue = secret
        s.add()
        #expect(s.problem?.contains("-25293") == true)
        #expect(s.draftValue == "")

        // The Keychain recovers: the vault still says the name is saved, so add refuses it.
        vault.failure = nil
        s.draftName = "API_TESTE"
        s.draftValue = secret
        s.add()
        #expect(s.problem?.contains("API_TESTE") == true)
        #expect(vault.lookup(project: project, name: "API_TESTE") == .value("old-value"))
        #expect(s.rows == ["API_TESTE"])
        #expect(s.draftValue == "")
    }

    @Test("F2 replace does not make again a name deleted since the list was read") func replaceDeleted() throws {
        let home = try tempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let vault = MemoryCredentialVault()
        try vault.save(project: project, name: "API_TESTE", value: "old-value")
        var s = screen(vault, home: home)
        s.load()
        try vault.delete(project: project, name: "API_TESTE")
        s.draftValue = secret
        s.replace(name: "API_TESTE")
        #expect(s.problem?.contains("API_TESTE") == true)
        #expect(s.problem?.contains(secret) == false)
        #expect(vault.lookup(project: project, name: "API_TESTE") == .notFound)
        #expect(s.rows == [])
        #expect(s.draftValue == "")
        #expect(try CredentialIndex(url: credentialIndexURL(home: home)).names(project: project) == [])
    }

    @Test("F3 the index keeps names saved elsewhere after the sheet loaded") func indexFromVault() throws {
        let home = try tempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let vault = MemoryCredentialVault()
        try vault.save(project: project, name: "API_TESTE", value: "old-value")
        var s = screen(vault, home: home)
        s.load()
        try vault.save(project: project, name: "OUTRA", value: "other")
        s.draftName = "NOVA"
        s.draftValue = secret
        s.add()
        #expect(s.problem == nil)
        #expect(s.rows == ["API_TESTE", "NOVA", "OUTRA"])
        #expect(try CredentialIndex(url: credentialIndexURL(home: home)).names(project: project) == ["API_TESTE", "NOVA", "OUTRA"])

        try vault.save(project: project, name: "MAIS", value: "more")
        s.draftValue = secret
        s.replace(name: "API_TESTE")
        #expect(try CredentialIndex(url: credentialIndexURL(home: home)).names(project: project) == ["API_TESTE", "MAIS", "NOVA", "OUTRA"])

        try vault.save(project: project, name: "ZETA", value: "z")
        s.delete(name: "NOVA")
        #expect(s.rows == ["API_TESTE", "MAIS", "OUTRA", "ZETA"])
        #expect(try CredentialIndex(url: credentialIndexURL(home: home)).names(project: project) == ["API_TESTE", "MAIS", "OUTRA", "ZETA"])
    }

    @Test("F3 the vault's names are read while the index lock is held") func namesReadUnderIndexLock() throws {
        let home = try tempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let vault = LockProbeVault(lockPath: credentialIndexURL(home: home).path + ".lock")
        try vault.inner.save(project: project, name: "API_TESTE", value: "old-value")
        var s = CredentialsScreen(project: project, vault: vault, index: CredentialIndex(url: credentialIndexURL(home: home)))
        s.load()
        s.draftName = "NOVA"
        s.draftValue = secret
        s.add()
        s.delete(name: "NOVA")
        #expect(s.problem == nil)
        // Every read that fed an index write found the lock taken by someone else (this screen's own write).
        #expect(vault.heldDuringIndexReads == [true, true, true])
    }

    @Test("F9 replace of a name gone, then a Keychain failure on the refresh, shows the status and claims no save") func replaceGoneThenKeychainFails() throws {
        let home = try tempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        // load sees the name; replace's check finds it gone; the refresh that follows fails.
        let vault = ScriptedNamesVault([.success(["API_TESTE"]), .success([]), .failure(.failed(status: -25293))])
        var s = CredentialsScreen(project: project, vault: vault, index: CredentialIndex(url: credentialIndexURL(home: home)))
        s.load()
        #expect(s.rows == ["API_TESTE"])
        s.draftValue = secret
        s.replace(name: "API_TESTE")
        #expect(s.problem?.contains("-25293") == true)
        #expect(s.problem?.contains("no longer saved") == false)
        #expect(s.problem?.contains("Saved") == false)
        #expect(s.problem?.contains(secret) == false)
        #expect(s.keychainFailed)
        #expect(try CredentialIndex(url: credentialIndexURL(home: home)).names(project: project) == ["API_TESTE"])
        #expect(s.draftValue == "")
        #expect(vault.inner.lookup(project: project, name: "API_TESTE") == .notFound)
    }
}

/// Answers names() from a script, one entry per call (the last one repeats): a list, or a Keychain status to throw.
private final class ScriptedNamesVault: CredentialVault, @unchecked Sendable {
    let inner = MemoryCredentialVault()
    private let lock = NSLock()
    private var script: [Result<[String], CredentialVaultError>]
    init(_ script: [Result<[String], CredentialVaultError>]) { self.script = script }

    func names(project: String) throws -> [String] {
        let next = lock.withLock { script.count > 1 ? script.removeFirst() : script[0] }
        return try next.get()
    }
    func lookup(project: String, name: String) -> CredentialLookup { inner.lookup(project: project, name: name) }
    func save(project: String, name: String, value: String) throws { try inner.save(project: project, name: name, value: value) }
    func delete(project: String, name: String) throws { try inner.delete(project: project, name: name) }
}

/// Records, for each names() read, whether the index lock was already held, by trying a non-blocking lock on it.
/// Reads made only to check a name before writing (add's and replace's first read) are not counted.
private final class LockProbeVault: CredentialVault, @unchecked Sendable {
    let inner = MemoryCredentialVault()
    let lockPath: String
    private let lock = NSLock()
    private var _held: [Bool] = []
    var heldDuringIndexReads: [Bool] { lock.withLock { _held } }
    init(lockPath: String) { self.lockPath = lockPath }

    func names(project: String) throws -> [String] {
        if FileManager.default.fileExists(atPath: lockPath) {
            let fd = open(lockPath, O_RDWR)
            if fd >= 0 {
                let free = flock(fd, LOCK_EX | LOCK_NB) == 0
                if free { _ = flock(fd, LOCK_UN) }
                close(fd)
                // A free lock is a check read (add or replace looking first); a held one is a read for the index.
                if !free { lock.withLock { _held.append(true) } }
            }
        }
        return try inner.names(project: project)
    }
    func lookup(project: String, name: String) -> CredentialLookup { inner.lookup(project: project, name: name) }
    func save(project: String, name: String, value: String) throws { try inner.save(project: project, name: name, value: value) }
    func delete(project: String, name: String) throws { try inner.delete(project: project, name: name) }
}
