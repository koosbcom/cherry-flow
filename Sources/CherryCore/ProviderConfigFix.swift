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

private func readJSONObject(_ data: Data) -> [String: Any]? {
    (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
}

private func readJSONObject(_ url: URL) -> [String: Any]? {
    (try? Data(contentsOf: url)).flatMap(readJSONObject)
}

private func isSet(_ value: Any?) -> Bool { value != nil && !(value is NSNull) }

/// Whether the JSON key at `path` is still a problem in `object`. Claude counts a key that is present at all;
/// Codex needs a key that is not null; Antigravity only the Gemini provider.
private func jsonProblem(_ provider: AgentProvider, _ object: [String: Any], path: [String]) -> Bool {
    switch (provider, path.count) {
    case (.claudeAgent, 1): object[path[0]] != nil
    case (.claudeAgent, 2): path[0] == "env" && (object["env"] as? [String: Any])?[path[1]] != nil
    case (.codex, 1): isSet(object[path[0]])
    case (.antigravity, 1): path[0] == "modelProvider" && object["modelProvider"] as? String == "gemini"
    default: false
    }
}

/// The file's lines split on LF only, so a CRLF line keeps its CR and joining with LF gives back the same bytes.
private func rawLines(_ data: Data) -> [Data] {
    data.split(separator: 0x0A, omittingEmptySubsequences: false).map { Data($0) }
}

/// For each line, the auth-method key it sets when it is one of `codexKeyLoginLines` and starts outside a
/// multi-line string; nil for every other line.
private func codexKeyLoginKeys(_ lines: [Data]) -> [String?] {
    var open: [Unicode.Scalar]? // the delimiter of the multi-line string the next line starts in
    return lines.map { raw in
        var text = String(decoding: raw, as: UTF8.self)
        if text.hasSuffix("\r") { text.removeLast() }
        let startsOutside = open == nil
        open = tomlStringState(after: Array(text.unicodeScalars), startingIn: open)
        return startsOutside ? codexKeyLoginKey(text) : nil
    }
}

/// The multi-line string delimiter still open at the end of `line`, if any. Works on Unicode scalars, not characters,
/// so a combining mark after a quote cannot hide a delimiter.
private func tomlStringState(after line: [Unicode.Scalar], startingIn start: [Unicode.Scalar]?) -> [Unicode.Scalar]? {
    var open = start
    var i = 0
    func starts(_ token: [Unicode.Scalar]) -> Bool { i + token.count <= line.count && Array(line[i..<i + token.count]) == token }
    let basic: [Unicode.Scalar] = ["\"", "\"", "\""], literal: [Unicode.Scalar] = ["'", "'", "'"]
    while i < line.count {
        if let delimiter = open {
            if delimiter == basic && line[i] == "\\" { i += 2; continue }
            if starts(delimiter) { open = nil; i += 3 } else { i += 1 }
            continue
        }
        switch line[i] {
        case "#": return nil
        case _ where starts(basic): open = basic; i += 3
        case _ where starts(literal): open = literal; i += 3
        case "\"":
            i += 1
            while i < line.count && line[i] != "\"" { i += line[i] == "\\" ? 2 : 1 }
            i += 1
        case "'":
            i += 1
            while i < line.count && line[i] != "'" { i += 1 }
            i += 1
        default: i += 1
        }
    }
    return open
}

/// The TOML key a line sets when it is one of `codexKeyLoginLines`, else nil.
private func codexKeyLoginKey(_ line: String) -> String? {
    var text = line.trimmingCharacters(in: .whitespaces)
    if let hash = text.firstIndex(of: "#") { text = text[..<hash].trimmingCharacters(in: .whitespaces) }
    let parts = text.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
    guard parts.count == 2 else { return nil }
    let value = parts[1].trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
    return codexKeyLoginLines.first { $0.key == parts[0] && $0.value == value }?.key
}

private func codexAuthFile(_ home: URL) -> URL { home.appendingPathComponent(".codex/auth.json") }

/// Files a provider's sign-out may change or delete, copied before it runs.
private func signOutFiles(_ provider: AgentProvider, home: URL) -> [URL] {
    switch provider {
    case .claudeAgent: [home.appendingPathComponent(".claude/.credentials.json")]
    case .codex: [codexAuthFile(home)]
    case .antigravity: []
    }
}

/// Settings files that make `provider` use a paid key. Reads key names only; values never leave this function.
/// Pass the provider's `loginState` as `login` to also report a key sign-in.
public func configIssues(_ provider: AgentProvider, home: URL = defaultHome, login: AgentLoginState? = nil) -> [ConfigIssue] {
    var issues: [ConfigIssue] = []
    switch provider {
    case .claudeAgent:
        let file = home.appendingPathComponent(".claude/settings.json")
        if let settings = readJSONObject(file) {
            let paths = [["apiKeyHelper"]] + apiKeyEnvironmentNames.map { ["env", $0] }
            for path in paths where jsonProblem(provider, settings, path: path) {
                issues.append(.jsonKey(provider, file: file, path: path))
            }
        }
    case .codex:
        let auth = codexAuthFile(home)
        if let object = readJSONObject(auth), jsonProblem(provider, object, path: ["OPENAI_API_KEY"]) {
            issues.append(.jsonKey(provider, file: auth, path: ["OPENAI_API_KEY"]))
        }
        let config = home.appendingPathComponent(".codex/config.toml")
        if let data = try? Data(contentsOf: config) {
            var seen = Set<String>()
            for case let key? in codexKeyLoginKeys(rawLines(data)) where seen.insert(key).inserted {
                issues.append(.tomlLine(provider, file: config, key: key))
            }
        }
    case .antigravity:
        let file = home.appendingPathComponent(".gemini/antigravity-cli/settings.json")
        if let object = readJSONObject(file), jsonProblem(provider, object, path: ["modelProvider"]) {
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

/// Copies every file named by `issues`, and every file a sign-out may touch, into a new backup folder (0700, files 0600).
/// Then removes only the problem keys that are still there and signs out key logins. Nothing changes when the copy fails
/// or a file changes after it was copied. Returns the new dated backup folder. Backups are never deleted.
@discardableResult
public func backupAndFix(
    _ issues: [ConfigIssue], home: URL = defaultHome, now: Date = Date(), runner: any CommandRunner,
    locate: ((AgentProvider) -> String?)? = nil
) throws -> URL {
    guard let provider = issues.first?.provider else { throw ConfigFixError(message: coreText("There is nothing to fix.", table: "Onboarding")) }
    guard issues.allSatisfy({ $0.provider == provider }) else {
        throw ConfigFixError(message: coreText("Fix one provider at a time.", table: "Onboarding"))
    }
    var files: [URL] = []
    for file in issues.compactMap(\.file) where !files.contains(file) { files.append(file) }

    // Order: dated folder, copies of every affected file (sign-out files included), key removal, sign-out last.
    // `codex logout` can delete auth.json, so it is copied first even when the sign-in is the only issue.
    let signsOut = issues.contains(.loginUsesKey(provider)) && provider.logoutArguments != nil
    var copied = files
    if signsOut {
        for file in signOutFiles(provider, home: home) where !copied.contains(file) && FileManager.default.fileExists(atPath: file.path) {
            copied.append(file)
        }
    }

    // Read and copy everything before the first write, so a failed copy leaves the settings as they were.
    let originals = try copied.map { file in
        do { return try Data(contentsOf: file) } catch { throw couldNotRead(file) }
    }
    let fixed = try zip(files, originals).map { file, data in try fixedContents(data, file: file, issues: issues.filter { $0.file == file }) }
    let root = providerConfigBackupRoot(provider, home: home)
    // Every run gets its own dated folder, made before any change or sign-out, even when nothing needs a copy.
    let folder = try makeBackupFolder(root, now: now)
    for (file, data) in zip(copied, originals) {
        try writeNew(folder.appendingPathComponent(file.lastPathComponent), data: data, mode: 0o600)
    }

    // A file that changed since it was read and copied is left alone, and so is every other file.
    for (file, data) in zip(copied, originals) where (try? Data(contentsOf: file)) != data { throw changedMeanwhile(file) }
    for (file, (data, original)) in zip(files, zip(fixed, originals)) where data != original {
        try replaceAtomically(file, with: data, expecting: original)
    }

    if signsOut { try signOut(provider, home: home, runner: runner, locate: locate) }
    return folder
}

/// `locate` finds the CLI that signs out; without one, it is searched in `home` and the PATH.
private func signOut(_ provider: AgentProvider, home: URL, runner: any CommandRunner, locate: ((AgentProvider) -> String?)?) throws {
    guard let arguments = provider.logoutArguments else { return }
    let cli = (locate.map { $0(provider) } ?? locateAgentCLI(provider, home: home.path)) ?? provider.binary
    // Only the exit status is read: sign-out output can name the account or show a key.
    guard runner.run([cli] + arguments, in: home).status == 0 else {
        throw ConfigFixError(message: coreText("Cherry Flow could not sign %@ out. Try again.", table: "Onboarding", provider.displayName))
    }
}

private func changedMeanwhile(_ file: URL) -> ConfigFixError {
    ConfigFixError(message: coreText("%@ changed while Cherry Flow was fixing it, so nothing was changed.", table: "Onboarding", file.lastPathComponent))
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

/// Writes through a temporary file next to the real file and renames it over that file, keeping its permissions.
/// A symbolic link stays a link: the file it points to is the one replaced. Stops when the file no longer holds `original`.
private func replaceAtomically(_ file: URL, with data: Data, expecting original: Data) throws {
    let target = file.resolvingSymlinksInPath()
    var info = stat()
    guard stat(target.path, &info) == 0 else { throw couldNotRead(file) }
    let mode = info.st_mode & 0o7777
    let temp = target.deletingLastPathComponent().appendingPathComponent(".\(target.lastPathComponent).cherry-\(UUID().uuidString)")
    do { try writeNew(temp, data: data, mode: mode) } catch {
        throw ConfigFixError(message: coreText("Cherry Flow could not change %@.", table: "Onboarding", file.lastPathComponent))
    }
    guard (try? Data(contentsOf: target)) == original else {
        unlink(temp.path)
        throw changedMeanwhile(file)
    }
    guard rename(temp.path, target.path) == 0 else {
        unlink(temp.path)
        throw ConfigFixError(message: coreText("Cherry Flow could not change %@.", table: "Onboarding", file.lastPathComponent))
    }
}

/// `data` without the problem keys that are still there; `data` itself when none is left.
private func fixedContents(_ data: Data, file: URL, issues: [ConfigIssue]) throws -> Data {
    let keys = Set(issues.compactMap { if case .tomlLine(_, _, let key) = $0 { key } else { nil } })
    if !keys.isEmpty {
        // Drop only the matching lines; every other line keeps its place and bytes, CR included.
        let lines = rawLines(data)
        let kept = zip(lines, codexKeyLoginKeys(lines)).filter { _, key in key.map { !keys.contains($0) } ?? true }.map(\.0)
        guard kept.count < lines.count else { return data }
        return Data(kept.joined(separator: [0x0A]))
    }
    guard var object = readJSONObject(data) else { throw couldNotRead(file) }
    var changed = false
    for case .jsonKey(let provider, _, let path) in issues where jsonProblem(provider, object, path: path) {
        changed = true
        if path.count == 1 {
            object.removeValue(forKey: path[0])
        } else if var env = object["env"] as? [String: Any] {
            env.removeValue(forKey: path[1])
            object["env"] = env.isEmpty ? nil : env
        }
    }
    guard changed else { return data }
    guard let fixed = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) else {
        throw couldNotRead(file)
    }
    return fixed
}
