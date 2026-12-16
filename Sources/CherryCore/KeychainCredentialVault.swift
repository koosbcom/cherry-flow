import Foundation
#if canImport(Security)
import Security
#endif

// The real CredentialVault, on the Security framework. Only the `cherry-flow` CLI uses it; the app reaches it through
// the CLI. Attributes follow AGENTS.md "Credentials Keychain": variant (c), the login keychain, default accessibility.

/// Status the vault reports when the Keychain answered 0 but gave back no readable text (errSecDecode).
public let credentialDecodeStatus: Int32 = -26275

/// What a `SecItemCopyMatching` status and its data mean for one name. -25300 is "not saved", any other non-zero status
/// is the vault breaking, and 0 needs UTF-8 data.
public func credentialLookup(status: Int32, data: Data?) -> CredentialLookup {
    switch status {
    case 0:
        guard let data, let text = String(data: data, encoding: .utf8) else { return .failed(status: credentialDecodeStatus) }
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
/// Errors carry only the status (and the name when it is invalid), never a value.
public final class KeychainCredentialVault: CredentialVault {
    public let service: String

    public init(service: String = "Cherry Flow credentials") {
        self.service = service
    }

    private func account(_ project: String, _ name: String) -> String { "\(project)/\(name)" }

    private func query(account: String? = nil) -> [String: Any] {
        var q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service]
        if let account { q[kSecAttrAccount as String] = account }
        return q
    }

    public func names(project: String) throws -> [String] {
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
            // The name has no "/", so the last one splits project from name even when the project has one.
            guard let account = item[kSecAttrAccount as String] as? String,
                  let slash = account.lastIndex(of: "/"),
                  account[..<slash] == project else { continue }
            names.insert(String(account[account.index(after: slash)...]))
        }
        return names.sorted()
    }

    public func lookup(project: String, name: String) -> CredentialLookup {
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
        var status = SecItemAdd(add as CFDictionary, nil)
        if status == errSecDuplicateItem {
            let change: [String: Any] = [kSecValueData as String: data]
            status = SecItemUpdate(query(account: account(project, name)) as CFDictionary, change as CFDictionary)
        }
        guard status == errSecSuccess else { throw CredentialVaultError.failed(status: status) }
    }

    public func delete(project: String, name: String) throws {
        let status = SecItemDelete(query(account: account(project, name)) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw CredentialVaultError.failed(status: status) }
    }
}
#endif
