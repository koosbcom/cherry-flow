import Foundation
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// One setting that makes a provider bill a paid key instead of the subscription.
/// Holds only file paths and key names, never a value read from the file.
public enum ConfigIssue: Hashable, Sendable {
    /// A JSON key, as a path from the top object (`["env", "ANTHROPIC_API_KEY"]`).
    case jsonKey(AgentProvider, file: URL, path: [String])
    /// A `config.toml` line `<key> = …` that forces key sign-in.
    case tomlLine(AgentProvider, file: URL, key: String)
    /// The provider is signed in with a key; fixed by signing out.
    case loginUsesKey(AgentProvider)

    public var provider: AgentProvider {
        switch self {
        case .jsonKey(let provider, _, _), .tomlLine(let provider, _, _), .loginUsesKey(let provider): provider
        }
    }

    public var file: URL? {
        switch self {
        case .jsonKey(_, let file, _), .tomlLine(_, let file, _): file
        case .loginUsesKey: nil
        }
    }

    /// One plain sentence for someone who never opened a settings file.
    public var summary: String {
        switch self {
        case .loginUsesKey(let provider):
            coreText("%@ is signed in with a paid key instead of your subscription. Cherry Flow can sign it out so you can sign in with your subscription.",
                     table: "Onboarding", provider.displayName)
        case .jsonKey(.antigravity, _, _):
            coreText("Antigravity is set to use a paid Gemini key instead of your subscription. Cherry Flow can fix this and keeps a copy of the current settings.",
                     table: "Onboarding")
        case .jsonKey(let provider, _, _), .tomlLine(let provider, _, _):
            coreText("%@ is using a paid key instead of your subscription. Cherry Flow can fix this and keeps a copy of the current settings.",
                     table: "Onboarding", provider.displayName)
        }
    }
}

public struct ConfigFixError: Error, Equatable, CustomStringConvertible {
    public let message: String
    public var description: String { message }
}

private let codexKeyLoginLines: [(key: String, value: String)] = [("forced_login_method", "api"), ("preferred_auth_method", "apikey")]

private func readJSONObject(_ url: URL) -> [String: Any]? {
    guard let data = try? Data(contentsOf: url) else { return nil }
    return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
}

private func isSet(_ value: Any?) -> Bool { value != nil && !(value is NSNull) }

/// The TOML key a line sets when it is one of `codexKeyLoginLines`, else nil.
private func codexKeyLoginKey(_ line: Substring) -> String? {
    var text = line.trimmingCharacters(in: .whitespaces)
    if let hash = text.firstIndex(of: "#") { text = text[..<hash].trimmingCharacters(in: .whitespaces) }
    let parts = text.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
    guard parts.count == 2 else { return nil }
    let value = parts[1].trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
    return codexKeyLoginLines.first { $0.key == parts[0] && $0.value == value }?.key
}

/// Settings files that make `provider` use a paid key. Reads key names only; values never leave this function.
/// Pass the provider's `loginState` as `login` to also report a key sign-in.
public func configIssues(_ provider: AgentProvider, home: URL = defaultHome, login: AgentLoginState? = nil) -> [ConfigIssue] {
    var issues: [ConfigIssue] = []
    switch provider {
    case .claudeAgent:
        let file = home.appendingPathComponent(".claude/settings.json")
        if let settings = readJSONObject(file) {
            if isSet(settings["apiKeyHelper"]) { issues.append(.jsonKey(provider, file: file, path: ["apiKeyHelper"])) }
            if let env = settings["env"] as? [String: Any] {
                for name in apiKeyEnvironmentNames where isSet(env[name]) {
                    issues.append(.jsonKey(provider, file: file, path: ["env", name]))
                }
            }
        }
    case .codex:
        let auth = home.appendingPathComponent(".codex/auth.json")
        if isSet(readJSONObject(auth)?["OPENAI_API_KEY"]) { issues.append(.jsonKey(provider, file: auth, path: ["OPENAI_API_KEY"])) }
        let config = home.appendingPathComponent(".codex/config.toml")
        if let data = try? Data(contentsOf: config), let text = String(data: data, encoding: .utf8) {
            var seen = Set<String>()
            for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
                if let key = codexKeyLoginKey(line), seen.insert(key).inserted {
                    issues.append(.tomlLine(provider, file: config, key: key))
                }
            }
        }
    case .antigravity:
        let file = home.appendingPathComponent(".gemini/antigravity-cli/settings.json")
        if readJSONObject(file)?["modelProvider"] as? String == "gemini" {
            issues.append(.jsonKey(provider, file: file, path: ["modelProvider"]))
        }
    }
    if login == .apiKeyLogin { issues.append(.loginUsesKey(provider)) }
    return issues
}

/// Where `backupAndFix` keeps copies for `provider`.
public func providerConfigBackupRoot(_ provider: AgentProvider, home: URL = defaultHome) -> URL {
    home.appendingPathComponent("Library/Application Support/Cherry Flow/backups/provider-config/\(provider.rawValue)", isDirectory: true)
}

/// Copies every file named by `issues` into a new backup folder (0700, files 0600), then removes only the problem keys
/// and signs out key logins. Nothing changes when the copy fails. Returns the backup folder. Backups are never deleted.
@discardableResult
public func backupAndFix(_ issues: [ConfigIssue], home: URL = defaultHome, now: Date = Date(), runner: any CommandRunner) throws -> URL {
    guard let provider = issues.first?.provider else { throw ConfigFixError(message: coreText("There is nothing to fix.", table: "Onboarding")) }
    guard issues.allSatisfy({ $0.provider == provider }) else {
        throw ConfigFixError(message: coreText("Fix one provider at a time.", table: "Onboarding"))
    }
    var files: [URL] = []
    for file in issues.compactMap(\.file) where !files.contains(file) { files.append(file) }

    // Read and copy everything before the first write, so a failed copy leaves the settings as they were.
    let originals = try files.map { file in
        do { return try Data(contentsOf: file) } catch { throw couldNotRead(file) }
    }
    let fixed = try zip(files, originals).map { file, data in try fixedContents(data, file: file, issues: issues.filter { $0.file == file }) }
    let folder = try makeBackupFolder(providerConfigBackupRoot(provider, home: home), now: now)
    for (file, data) in zip(files, originals) {
        try writeNew(folder.appendingPathComponent(file.lastPathComponent), data: data, mode: 0o600)
    }

    for (file, data) in zip(files, fixed) { try replaceAtomically(file, with: data) }

    if issues.contains(.loginUsesKey(provider)), let arguments = provider.logoutArguments {
        let cli = locateAgentCLI(provider, home: home.path) ?? provider.binary
        // Only the exit status is read: sign-out output can name the account.
        guard runner.run([cli] + arguments, in: home).status == 0 else {
            throw ConfigFixError(message: coreText("Cherry Flow could not sign %@ out. Try again.", table: "Onboarding", provider.displayName))
        }
    }
    return folder
}

private func couldNotRead(_ file: URL) -> ConfigFixError {
    ConfigFixError(message: coreText("Cherry Flow could not read %@, so nothing was changed.", table: "Onboarding", file.lastPathComponent))
}

private func couldNotSave(_ file: URL) -> ConfigFixError {
    ConfigFixError(message: coreText("Cherry Flow could not save a copy of %@, so nothing was changed.", table: "Onboarding", file.lastPathComponent))
}

private func makeBackupFolder(_ root: URL, now: Date) throws -> URL {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "yyyyMMdd-HHmmss"
    let stamp = formatter.string(from: now)
    do {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    } catch {
        throw couldNotSave(root)
    }
    var attempt = 1
    while true {
        let folder = root.appendingPathComponent(attempt == 1 ? stamp : "\(stamp)-\(attempt)", isDirectory: true)
        if mkdir(folder.path, 0o700) == 0 {
            guard chmod(folder.path, 0o700) == 0 else { throw couldNotSave(folder) }
            return folder
        }
        guard errno == EEXIST else { throw couldNotSave(folder) }
        attempt += 1
    }
}

/// Creates `file`, which must not exist yet, with `mode` from the start.
private func writeNew(_ file: URL, data: Data, mode: mode_t) throws {
    let fd = open(file.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, mode)
    guard fd >= 0 else { throw couldNotSave(file) }
    var ok = fchmod(fd, mode) == 0
    if ok {
        ok = data.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let written = write(fd, buffer.baseAddress! + offset, buffer.count - offset)
                if written < 0 { if errno == EINTR { continue }; return false }
                offset += written
            }
            return true
        }
    }
    ok = (fsync(fd) == 0) && ok
    ok = (close(fd) == 0) && ok
    if !ok { unlink(file.path); throw couldNotSave(file) }
}

/// Writes through a temporary file in the same folder and renames it over `file`, keeping `file`'s permissions.
private func replaceAtomically(_ file: URL, with data: Data) throws {
    var info = stat()
    guard stat(file.path, &info) == 0 else { throw couldNotRead(file) }
    let mode = info.st_mode & 0o7777
    let temp = file.deletingLastPathComponent().appendingPathComponent(".\(file.lastPathComponent).cherry-\(UUID().uuidString)")
    do { try writeNew(temp, data: data, mode: mode) } catch {
        throw ConfigFixError(message: coreText("Cherry Flow could not change %@.", table: "Onboarding", file.lastPathComponent))
    }
    guard rename(temp.path, file.path) == 0 else {
        unlink(temp.path)
        throw ConfigFixError(message: coreText("Cherry Flow could not change %@.", table: "Onboarding", file.lastPathComponent))
    }
}

private func fixedContents(_ data: Data, file: URL, issues: [ConfigIssue]) throws -> Data {
    if issues.contains(where: { if case .tomlLine = $0 { true } else { false } }) {
        guard let text = String(data: data, encoding: .utf8) else { throw couldNotRead(file) }
        let keys = Set(issues.compactMap { if case .tomlLine(_, _, let key) = $0 { key } else { nil } })
        // Drop only the matching lines; every other line keeps its place and bytes.
        let kept = text.split(separator: "\n", omittingEmptySubsequences: false).filter { line in
            guard let key = codexKeyLoginKey(line) else { return true }
            return !keys.contains(key)
        }
        return Data(kept.joined(separator: "\n").utf8)
    }
    guard var object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { throw couldNotRead(file) }
    for case .jsonKey(_, _, let path) in issues {
        if path.count == 1 {
            object.removeValue(forKey: path[0])
        } else if path.count == 2, path[0] == "env", var env = object["env"] as? [String: Any] {
            env.removeValue(forKey: path[1])
            object["env"] = env.isEmpty ? nil : env
        }
    }
    guard let fixed = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) else {
        throw couldNotRead(file)
    }
    return fixed
}
