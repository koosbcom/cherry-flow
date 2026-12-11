import Foundation

// Step 9, part 4: upkeep. Which drafts' copies in feature-files/ may go (the app deletes only what this returns), and the tool
// check behind Settings ▸ Advanced ▸ Check: each tool's version, or what is wrong in plain words.

// MARK: Feature files

/// One `feature-files/<draft>` folder and the newest change in it.
public struct FeatureFilesFolder: Equatable, Sendable {
    public var name: String
    public var modified: Date
    public init(name: String, modified: Date) { self.name = name; self.modified = modified }
}

/// Folder names to remove: untouched for `days`, and their draft is gone or its cards were created. A draft still being worked on,
/// or archived (it can be restored), keeps its folder. Nil drafts (some board's file could not be read) or days under 1: nothing.
public func featureFoldersToClean(_ folders: [FeatureFilesFolder], drafts: [FeatureDraft]?, days: Int, now: Date, keeping: [String] = []) -> [String] {
    guard let drafts, days >= 1 else { return [] }
    let root = URL(fileURLWithPath: "/")
    let byFolder = Dictionary(grouping: drafts) { featureFileFolder(base: root, draft: $0.id).lastPathComponent }
    let cutoff = now.addingTimeInterval(-Double(days) * 86_400)
    return folders.filter { f in
        let owners = byFolder[f.name] ?? []
        guard owners.allSatisfy({ $0.phase == .created }) else { return false }
        let last = owners.map(\.touchedAt).reduce(f.modified, max)
        return last < cutoff
    }.map(\.name).sorted()
}

/// The drafts of every board (`feature-drafts-<board>.json`). Nil when the folder or any board's file can't be read, so nothing is
/// taken for gone by mistake. Files kept aside as unreadable are not boards.
public func loadAllFeatureDrafts(in folder: URL) -> [FeatureDraft]? {
    guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return nil }
    var all: [FeatureDraft] = []
    for name in names where name.hasPrefix("feature-drafts-") && name.hasSuffix(".json") && !name.contains(".unreadable-") {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent(name)), let book = try? JSONDecoder().decode(FeatureDrafts.self, from: data) else { return nil }
        all += book.drafts.values
    }
    return all
}

/// The folders under `<base>/feature-files`, each with the newest modification of the folder or anything in it.
public func featureFilesFolders(base: URL) -> [FeatureFilesFolder] {
    let files = FileManager.default, root = base.appendingPathComponent("feature-files")
    func modified(_ path: String) -> Date? { (try? files.attributesOfItem(atPath: path))?[.modificationDate] as? Date }
    guard let names = try? files.contentsOfDirectory(atPath: root.path) else { return [] }
    return names.sorted().compactMap { name in
        let dir = root.appendingPathComponent(name)
        var isDir: ObjCBool = false
        guard files.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue, var newest = modified(dir.path) else { return nil }
        for case let inside as String in files.enumerator(atPath: dir.path)?.allObjects ?? [] {
            if let m = modified(dir.appendingPathComponent(inside).path), m > newest { newest = m }
        }
        return FeatureFilesFolder(name: name, modified: newest)
    }
}

// MARK: Tool check

/// The graphify version the dispatcher's cards expect, unless config.json pins another.
public let graphifyPin = "0.9.129"

/// config.json's `graphify.version`, else `graphifyPin`.
public func graphifyPinned(config: Data?) -> String {
    struct C: Decodable { struct G: Decodable { var version: String? }; var graphify: G? }
    return config.flatMap { try? JSONDecoder().decode(C.self, from: $0) }?.graphify?.version ?? graphifyPin
}

/// Runs a program directly, never asking for input. Nil when it did not finish within `timeout` (it is then stopped);
/// status 127 when it could not be started.
public func runTool(_ executable: String, _ arguments: [String], timeout: TimeInterval, environment: [String: String]? = nil) -> CommandResult? {
    let p = Process(), out = Pipe(), err = Pipe()
    p.executableURL = URL(fileURLWithPath: executable)
    p.arguments = arguments
    var env = environment ?? ProcessInfo.processInfo.environment
    env["GIT_TERMINAL_PROMPT"] = "0"; env["GH_PROMPT_DISABLED"] = "1"
    p.environment = env
    p.standardOutput = out; p.standardError = err; p.standardInput = FileHandle.nullDevice
    let finished = DispatchSemaphore(value: 0)
    p.terminationHandler = { _ in finished.signal() }
    do { try p.run() } catch { return CommandResult(status: 127, out: "", err: "") }
    final class Read: @unchecked Sendable { var data = Data() }
    let o = Read(), e = Read(), reads = DispatchGroup(), oh = out.fileHandleForReading, eh = err.fileHandleForReading
    DispatchQueue.global().async(group: reads) { o.data = oh.readDataToEndOfFile() }
    DispatchQueue.global().async(group: reads) { e.data = eh.readDataToEndOfFile() }
    guard finished.wait(timeout: .now() + timeout) == .success else { p.terminate(); return nil }
    // A child it left behind may hold the pipes open; what was printed by then is enough.
    let complete = reads.wait(timeout: .now() + 2) == .success
    return CommandResult(status: p.terminationStatus, out: complete ? String(decoding: o.data, as: UTF8.self) : "", err: complete ? String(decoding: e.data, as: UTF8.self) : "")
}

/// The first `x.y.z` in what a tool printed.
public func firstVersion(_ text: String) -> String? {
    var parts: [String] = [], current = ""
    func end() { if !current.isEmpty { parts.append(current); current = "" } }
    for ch in text {
        if ch.isASCII && ch.isNumber { current.append(ch); continue }
        if ch == ".", !current.isEmpty { end(); continue }
        end()
        if parts.count >= 3 { break }
        parts = []
    }
    end()
    return parts.count >= 3 ? parts.prefix(3).joined(separator: ".") : nil
}

private func firstLine(_ s: String) -> String? {
    s.split(whereSeparator: \.isNewline).lazy.map { $0.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty }.map { String($0.prefix(200)) }
}

/// The version, "works" when it ran but printed none, or what is wrong. `expected`: the version it must be.
public func toolReport(_ tool: String, _ result: CommandResult?, expected: String? = nil, timeout: Int = 10) -> String {
    guard let r = result else { return "\(tool) did not answer within \(timeout) seconds" }
    guard r.status == 0 else {
        if r.status == 127, firstLine(r.err) == nil, firstLine(r.out) == nil { return "\(tool) could not be started" }
        return "\(tool) failed: \(firstLine(r.err) ?? firstLine(r.out) ?? "exit status \(r.status)")"
    }
    guard let v = firstVersion(r.out + "\n" + r.err) else { return "works" }
    if let expected, v != expected {
        let fix = tool == "graphify" ? #". Run: uv tool install --force "graphifyy[terraform]==\#(expected)""# : ""
        return "\(v) is installed, not \(expected)\(fix)"
    }
    return v
}

/// gh's version, and whether it is signed in (`gh auth status`).
public func ghReport(version: CommandResult?, auth: CommandResult?, timeout: Int = 10) -> String {
    guard let vr = version, vr.status == 0 else { return toolReport("gh", version, timeout: timeout) }
    let v = toolReport("gh", vr, timeout: timeout)
    guard let a = auth else { return "\(v), but gh auth status did not answer" }
    return a.status == 0 ? v : "\(v), but not signed in: run gh auth login"
}

/// Where tools are looked for: Homebrew, /usr/local, uv's ~/.local/bin, then PATH. An app opened from Finder has a short PATH.
public func toolSearchDirs(home: String, path: String?) -> [String] {
    var dirs = ["/opt/homebrew/bin", "/usr/local/bin", (home as NSString).appendingPathComponent(".local/bin")]
    for d in (path ?? "").split(separator: ":").map(String.init) where !d.isEmpty && !dirs.contains(d) { dirs.append(d) }
    return dirs
}

/// The path set in Settings (`~` expanded), else the first executable `name` in `dirs`.
public func findTool(_ name: String, configured: String?, dirs: [String], home: String = NSHomeDirectory(), isExecutable: (String) -> Bool = FileManager.default.isExecutableFile) -> String? {
    if let set = configured?.trimmingCharacters(in: .whitespacesAndNewlines), !set.isEmpty {
        return set.hasPrefix("~/") ? (home as NSString).appendingPathComponent(String(set.dropFirst(2))) : set
    }
    return dirs.lazy.map { ($0 as NSString).appendingPathComponent(name) }.first(where: isExecutable)
}
