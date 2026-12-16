import Foundation
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

// Credentials for agents: which names are valid, which ones a card asked for, how a vault answers, when a card gets
// one, and the names-only index. No Keychain here: the app plugs its own vault in, tests use MemoryCredentialVault.

/// Names a credential may not take: the shell and the loader read them, and `CHERRY_FLOW_` is Cherry Flow's own.
private let reservedCredentialNames: Set<String> = ["PATH", "HOME", "USER", "SHELL", "TMPDIR", "PWD", "LANG"]
private let reservedCredentialPrefixes = ["DYLD_", "LD_", "CHERRY_FLOW_"]

/// Why `name` cannot name a credential, or nil when it can. Valid is `^[A-Z][A-Z0-9_]{0,63}$`, minus the reserved names.
public func credentialNameProblem(_ name: String) -> String? {
    let chars = Array(name.unicodeScalars)
    let shaped = (1...64).contains(chars.count)
        && ("A"..."Z").contains(chars[0])
        && chars.allSatisfy { ("A"..."Z").contains($0) || ("0"..."9").contains($0) || $0 == "_" }
    if !shaped {
        return coreText("Use 1 to 64 capital letters, digits or underscores, starting with a letter.", table: "Credentials")
    }
    if reservedCredentialNames.contains(name) {
        return coreText("%@ is reserved by the system.", table: "Credentials", name)
    }
    if let prefix = reservedCredentialPrefixes.first(where: { name.hasPrefix($0) }) {
        return coreText("Names starting with %@ are reserved.", table: "Credentials", prefix)
    }
    return nil
}

/// The credential names on the card's `Needs access:` line, in order and without repeats. The word `none`, the dispatcher's
/// own `aws profile `…`` and `Keychain `…`` items (whole, commas inside the backticks included) and tokens that are not
/// valid names are left out. A bare name such as `KEYCHAIN_API` or `NONE` is a name.
public func credentialNeeds(desc: String) -> [String] {
    guard let m = desc.firstMatch(of: /(?m)^Needs access:[ \t]*(.*?)[ \t\r]*$/) else { return [] }
    var names: [String] = []
    for raw in needsItems(String(m.1)) {
        let item = raw.trimmingCharacters(in: .whitespaces)
        if item == "none" || item.wholeMatch(of: /(?i:aws profile|keychain)[ \t]+`[^`]*`/.matchingSemantics(.unicodeScalar)) != nil { continue }
        if credentialNameProblem(item) == nil, !names.contains(item) { names.append(item) }
    }
    return names
}

/// Splits the `Needs access:` line on the commas outside backticks. Walks Unicode scalars, not Characters, so a combining
/// mark after a backtick or comma cannot hide it.
private func needsItems(_ line: String) -> [String] {
    var items: [String] = [], current = String.UnicodeScalarView(), quoted = false
    for scalar in line.unicodeScalars {
        if scalar == "`" { quoted.toggle() }
        if scalar == ",", !quoted { items.append(String(current)); current = String.UnicodeScalarView() } else { current.append(scalar) }
    }
    items.append(String(current))
    return items
}

/// What a vault says about one name. `failed` is the vault breaking (for example -25293), never "not saved".
public enum CredentialLookup: Equatable, Sendable {
    case value(String)
    case notFound
    case failed(status: Int32)
}

public enum CredentialVaultError: Error, Equatable, Sendable {
    case failed(status: Int32)
    case invalidName(String)
}

/// Where credential values live, per project. The Keychain one is in the app; this file never touches it.
public protocol CredentialVault: Sendable {
    func names(project: String) throws -> [String]
    func lookup(project: String, name: String) -> CredentialLookup
    /// Creates the credential or replaces its value.
    func save(project: String, name: String, value: String) throws
    func delete(project: String, name: String) throws
}

/// A vault in memory, for tests. Set `failure` to a status to make every call fail as a broken Keychain would.
public final class MemoryCredentialVault: CredentialVault, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: [String: String]] = [:]
    private var _failure: Int32?
    private var _lookups: [String] = []

    public init() {}

    public var failure: Int32? {
        get { lock.withLock { _failure } }
        set { lock.withLock { _failure = newValue } }
    }

    /// Every name looked up, in order: shows whether a grant reached the vault.
    public var lookups: [String] { lock.withLock { _lookups } }

    public func names(project: String) throws -> [String] {
        try lock.withLock {
            if let status = _failure { throw CredentialVaultError.failed(status: status) }
            return (values[project] ?? [:]).keys.sorted()
        }
    }

    public func lookup(project: String, name: String) -> CredentialLookup {
        lock.withLock {
            _lookups.append(name)
            if let status = _failure { return .failed(status: status) }
            return values[project]?[name].map { .value($0) } ?? .notFound
        }
    }

    public func save(project: String, name: String, value: String) throws {
        if credentialNameProblem(name) != nil { throw CredentialVaultError.invalidName(name) }
        try lock.withLock {
            if let status = _failure { throw CredentialVaultError.failed(status: status) }
            values[project, default: [:]][name] = value
        }
    }

    public func delete(project: String, name: String) throws {
        try lock.withLock {
            if let status = _failure { throw CredentialVaultError.failed(status: status) }
            values[project]?[name] = nil
        }
    }
}

/// Whether a card gets its credentials now.
public enum CredentialGrant: Equatable, Sendable {
    /// Only the names the card asked for, with their values. Empty when it asked for none.
    case granted([String: String])
    /// The card is not in the build list, so it gets nothing.
    case notBuilding(list: String)
    /// Names the card asked for that the project has not saved.
    case missing([String])
    /// The vault failed on this name: nothing runs, and nothing counts as missing.
    case keychainFailed(name: String, status: Int32)

    /// Why the card got nothing, in English for the card, the thread and the logs. Nil when granted.
    public var refusal: String? {
        switch self {
        case .granted: return nil
        case .notBuilding(let list): return "Credentials go only to a card in Building; this one is in \(list)."
        case .missing(let names): return "Credentials not saved for this project: \(names.joined(separator: ", "))."
        case .keychainFailed(let name, let status): return "Keychain failed reading \(name) (status \(status)). Nothing runs until it works again."
        }
    }
}

/// Decides what a card in `list` gets from `vault`. Only a card in Building (or the old Doing) reaches the vault, and it
/// gets only the names on its `Needs access:` line. A vault failure on any name wins over names that are missing.
public func credentialGrant(project: String, list: String, desc: String, vault: any CredentialVault) -> CredentialGrant {
    guard ListKind(listName: list) == .building || list == "Doing" else { return .notBuilding(list: list) }
    var granted: [String: String] = [:], missing: [String] = []
    for name in credentialNeeds(desc: desc) {
        switch vault.lookup(project: project, name: name) {
        case .value(let value): granted[name] = value
        case .notFound: missing.append(name)
        case .failed(let status): return .keychainFailed(name: name, status: status)
        }
    }
    return missing.isEmpty ? .granted(granted) : .missing(missing)
}

/// The one default place of the names index, next to `agent.sock`.
public func credentialIndexURL(home: URL) -> URL {
    home.appendingPathComponent("Library/Application Support/Cherry Flow/credential-names.json")
}

/// `credential-names.json`: `{"<project>": ["NAME", …]}`. Names only, never values, so it can be read without the Keychain.
public enum CredentialIndexError: Error, Equatable, Sendable {
    /// The lock file at this path could not be opened or locked.
    case cannotLock(String)
}

public struct CredentialIndex: Sendable {
    public let url: URL
    public init(url: URL) { self.url = url }

    /// Every project's names. A missing file is an empty index.
    public func load() throws -> [String: [String]] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [:] }
        return try JSONDecoder().decode([String: [String]].self, from: Data(contentsOf: url))
    }

    public func names(project: String) throws -> [String] { try load()[project] ?? [] }

    /// Replaces one project's names, sorted and without repeats; invalid names are dropped, and no names drops the project.
    /// Read, change and write run under a lock on `<file>.lock`, so the app, CherryAgent and `cherry-flow run` saving at
    /// once never drop each other's projects.
    public func save(project: String, names: [String]) throws {
        try save(project: project) { names }
    }

    /// Like `save(project:names:)`, with the names read by `names` while the lock is held: a vault read and the write
    /// that follows it cannot interleave with another writer's read and write (CF-307 F3). A throwing `names` writes nothing.
    public func save(project: String, names: () throws -> [String]) throws {
        let folder = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let lockPath = folder.appendingPathComponent(url.lastPathComponent + ".lock").path
        let fd = open(lockPath, O_CREAT | O_RDWR, 0o600)
        guard fd >= 0 else { throw CredentialIndexError.cannotLock(lockPath) }
        defer { _ = close(fd) } // closing drops the lock
        var locked = flock(fd, LOCK_EX)
        while locked != 0 && errno == EINTR { locked = flock(fd, LOCK_EX) }
        guard locked == 0 else { throw CredentialIndexError.cannotLock(lockPath) }

        let fresh = try names()
        var all = try load()
        let clean = Set(fresh.filter { credentialNameProblem($0) == nil }).sorted()
        all[project] = clean.isEmpty ? nil : clean
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(all).write(to: url, options: .atomic)
    }

    /// Writes the vault's names for `project`. A vault that fails leaves the index as it was.
    public func sync(project: String, vault: any CredentialVault) throws {
        try save(project: project) { try vault.names(project: project) }
    }

    /// The names the card asks for that the index does not hold for `project`.
    public func missing(project: String, desc: String) throws -> [String] {
        let saved = Set(try names(project: project))
        return credentialNeeds(desc: desc).filter { !saved.contains($0) }
    }
}
