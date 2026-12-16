import Foundation
#if canImport(Security)
import Security
import Darwin
#endif

// The real CredentialVault, on the Security framework. Only the `cherry-flow` CLI uses it; the app reaches it through
// the CLI. Attributes follow AGENTS.md "Credentials Keychain": variant (c), the login keychain, default accessibility.

/// Status the vault reports when the Keychain answered 0 but gave back no readable text (errSecDecode).
public let credentialDecodeStatus: Int32 = -26275

/// What a `SecItemCopyMatching` status and its data mean for one name. -25300 is "not saved", any other non-zero status
/// is the vault breaking, and 0 needs valid UTF-8 data. The value comes back scalar for scalar, a leading U+FEFF included.
public func credentialLookup(status: Int32, data: Data?) -> CredentialLookup {
    switch status {
    case 0:
        guard let data, let text = String(validating: data, as: UTF8.self) else { return .failed(status: credentialDecodeStatus) }
        return .value(text)
    case -25300:
        return .notFound
    default:
        return .failed(status: status)
    }
}

#if canImport(Security)
/// Generic password items, one per project and name, with account `<project>/<NAME>`. `project` is always the stored
/// project name (the dispatcher's title prefix, kept on rename), never the shown one: convert with the stored/shown
/// mapping in `CardParsing.swift`. Renaming a project moves nothing, so its credentials stay under the stored name.
/// Errors carry only the status (and the name when it is invalid), never a value. Names are checked before any query,
/// so a name with "/" can never reach another project's item.
public final class KeychainCredentialVault: CredentialVault {
    public let service: String
    private let lockPath: String

    public init(service: String = "Cherry Flow credentials") {
        self.service = service
        lockPath = Self.lockDirectory() + "/" + Self.lockFileName(service: service)
    }

    /// The lock file's name: a 64-bit FNV-1a hash of the service's UTF-8 bytes, written by hand so every process and
    /// every run gets the same name, whatever the service's length or characters.
    static func lockFileName(service: String) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in service.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        let hex = String(hash, radix: 16)
        return "cherry-flow-keychain-" + String(repeating: "0", count: 16 - hex.count) + hex + ".lock"
    }

    /// The per-user temporary folder from the system, not from TMPDIR, so every process of the user shares one lock.
    private static func lockDirectory() -> String {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        if confstr(_CS_DARWIN_USER_TEMP_DIR, &buffer, buffer.count) > 0 {
            let path = String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            if !path.isEmpty { return path.hasSuffix("/") ? String(path.dropLast()) : path }
        }
        return NSTemporaryDirectory()
    }

    /// Writes hold the lock alone and listings share it, across threads and processes: the login keychain's
    /// kSecMatchLimitAll search can skip items while another writer adds or deletes in the same service.
    private func withLock<T>(exclusive: Bool, _ body: () throws -> T) throws -> T {
        let fd = open(lockPath, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw CredentialVaultError.failed(status: errSecIO) }
        defer { close(fd) }
        while flock(fd, exclusive ? LOCK_EX : LOCK_SH) != 0 {
            if errno != EINTR { throw CredentialVaultError.failed(status: errSecIO) }
        }
        return try body()
    }

    private func account(_ project: String, _ name: String) -> String { "\(project)/\(name)" }

    private func query(account: String? = nil) -> [String: Any] {
        var q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service]
        if let account { q[kSecAttrAccount as String] = account }
        return q
    }

    public func names(project: String) throws -> [String] {
        try withLock(exclusive: false) { try unlockedNames(project: project) }
    }

    private func unlockedNames(project: String) throws -> [String] {
        var q = query()
        q[kSecReturnAttributes as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitAll
        var result: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &result)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess else { throw CredentialVaultError.failed(status: status) }
        let items = result as? [[String: Any]] ?? []
        var names: Set<String> = []
        for item in items {
            // The name has no "/", so the last one splits project from name even when the project has one. Scalars, not
            // Characters: a project ending in a prepended mark (U+0600) would fuse with the "/" into one Character.
            guard let account = (item[kSecAttrAccount as String] as? String)?.unicodeScalars,
                  let slash = account.lastIndex(of: "/"),
                  account[..<slash].elementsEqual(project.unicodeScalars) else { continue }
            names.insert(String(String.UnicodeScalarView(account[account.index(after: slash)...])))
        }
        return names.sorted()
    }

    public func lookup(project: String, name: String) -> CredentialLookup {
        // A name that cannot be saved has nothing behind it, and must not reach another project's item.
        if credentialNameProblem(name) != nil { return .notFound }
        var q = query(account: account(project, name))
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &result)
        return credentialLookup(status: status, data: result as? Data)
    }

    public func save(project: String, name: String, value: String) throws {
        if credentialNameProblem(name) != nil { throw CredentialVaultError.invalidName(name) }
        let data = Data(value.utf8)
        var add = query(account: account(project, name))
        add[kSecValueData as String] = data
        let status = try withLock(exclusive: true) { () -> OSStatus in
            let added = SecItemAdd(add as CFDictionary, nil)
            guard added == errSecDuplicateItem else { return added }
            let change: [String: Any] = [kSecValueData as String: data]
            return SecItemUpdate(query(account: account(project, name)) as CFDictionary, change as CFDictionary)
        }
        guard status == errSecSuccess else { throw CredentialVaultError.failed(status: status) }
    }

    public func delete(project: String, name: String) throws {
        if credentialNameProblem(name) != nil { throw CredentialVaultError.invalidName(name) }
        let status = try withLock(exclusive: true) { SecItemDelete(query(account: account(project, name)) as CFDictionary) }
        guard status == errSecSuccess || status == errSecItemNotFound else { throw CredentialVaultError.failed(status: status) }
    }
}
#endif
