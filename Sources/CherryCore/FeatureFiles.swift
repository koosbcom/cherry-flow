import Foundation

// Documents he attaches while planning a feature (decided 2026-12-09): each is copied into Cherry Flow's own folder and the
// helpers get the copy's absolute path, which they open with their own read-only tools. Links stay links, in `attachments`.

extension FeatureDraft {
    /// Adds a copied document. Refused (false, no change) for a second file of the same name and size, and once the cards are created.
    /// Allowed while locked: the planner gets it with his next request.
    @discardableResult public mutating func attach(_ file: FeatureFile, now: Date) -> Bool {
        guard phase != .created, created.isEmpty, !files.contains(where: { $0.name == file.name && $0.bytes == file.bytes }) else { return false }
        files.append(file)
        touch(now)
        return true
    }

    /// Takes a document off the draft, so no later prompt names it. False if there is no such file.
    @discardableResult public mutating func detach(id: String, now: Date) -> Bool {
        guard let i = files.firstIndex(where: { $0.id == id }) else { return false }
        files.remove(at: i)
        touch(now)
        return true
    }

    /// The helper in `role` has been given these files.
    public mutating func markSent(_ ids: [String], to role: FeatureRole, now: Date) {
        for i in files.indices where ids.contains(files[i].id) { files[i].sentTo.insert(role) }
        touch(now)
    }

    /// "Try again" after a helper could not open them: they go with that helper's next turn.
    public mutating func markUnsent(_ ids: [String], for role: FeatureRole, now: Date) {
        for i in files.indices where ids.contains(files[i].id) { files[i].sentTo.remove(role) }
        touch(now)
    }

    /// The files the helper in `role` has not been given yet, in the order he attached them.
    public func unsent(for role: FeatureRole) -> [FeatureFile] { files.filter { !$0.sentTo.contains(role) } }

    /// The files a helper could not open, matched by the path or the name it gave back.
    public func files(named given: [String]) -> [FeatureFile] {
        files.filter { f in given.contains { g in g == f.path || g == f.name || g == (f.path as NSString).lastPathComponent } }
    }

    private mutating func touch(_ now: Date) { revision += 1; touchedAt = now }
}

/// `<base>/feature-files/<draft id>`: where one draft's copies live. The id is cut to letters, digits and dashes.
public func featureFileFolder(base: URL, draft: String) -> URL {
    let safe = String(draft.unicodeScalars.filter { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "-") }.map(Character.init))
    return base.appendingPathComponent("feature-files").appendingPathComponent(safe.isEmpty ? "draft" : safe, isDirectory: true)
}

/// Removes a draft's folder of copied files. Does nothing when the folder is already absent.
public func deleteFeatureFileFolder(base: URL, draft: String) throws {
    let folder = featureFileFolder(base: base, draft: draft)
    do {
        try FileManager.default.removeItem(at: folder)
    } catch {
        if isMissingFileError(error) { return }
        throw error
    }
}

private func isMissingFileError(_ error: Error) -> Bool {
    if let cocoa = error as? CocoaError, cocoa.code == .fileNoSuchFile || cocoa.code == .fileReadNoSuchFile { return true }
    if let posix = error as? POSIXError, posix.code == .ENOENT { return true }
    let ns = error as NSError
    if ns.domain == NSCocoaErrorDomain &&
        (ns.code == CocoaError.fileNoSuchFile.rawValue || ns.code == CocoaError.fileReadNoSuchFile.rawValue) {
        return true
    }
    if ns.domain == NSPOSIXErrorDomain && ns.code == Int(POSIXErrorCode.ENOENT.rawValue) { return true }
    if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? NSError { return isMissingFileError(underlying) }
    return false
}

/// A name for the copy that no file in the folder has yet (ignoring case, as the Mac's disks do): "brief 2.pdf" after "brief.pdf".
/// Keeps the extension. Path separators become dashes; control characters and those the Finder or other desktops refuse are dropped,
/// as are leading dots, so a copy is never hidden.
public func copyName(_ name: String, existing: Set<String>) -> String {
    let dashes: Set<Character> = ["/", "\\", ":"], dropped: Set<Character> = ["<", ">", "\"", "|", "?", "*"]
    let cleaned = String(name.compactMap { c -> Character? in
        if dashes.contains(c) { return "-" }
        if dropped.contains(c) || c.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0) }) { return nil }
        return c
    })
    var safe = Substring(cleaned.trimmingCharacters(in: .whitespaces))
    while let first = safe.first, first == "." || first == "-" || first == " " { safe = safe.dropFirst() }
    while let last = safe.last, last == "." || last == " " { safe = safe.dropLast() }
    let whole = safe.isEmpty ? "file" : String(safe)
    var stem = whole, ext = ""
    if let dot = whole.lastIndex(of: "."), dot != whole.startIndex {
        stem = String(whole[..<dot]); ext = String(whole[dot...])
    }
    stem = String(stem.prefix(120)); ext = String(ext.prefix(16))
    let taken = Set(existing.map { $0.lowercased() })
    var n = 1, candidate = stem + ext
    while taken.contains(candidate.lowercased()) { n += 1; candidate = "\(stem) \(n)\(ext)" }
    return candidate
}

/// "900 bytes", "40 KB", "2.4 MB", counted in thousands as the Finder counts.
public func fileSize(_ bytes: Int64) -> String {
    if bytes < 1_000 { return "\(bytes) bytes" }
    if bytes < 1_000_000 { return "\(Int((Double(bytes) / 1_000).rounded())) KB" }
    return String(format: "%.1f MB", Double(bytes) / 1_000_000)
}

/// The largest file Cherry Flow copies for the helpers.
public let featureFileLimit: Int64 = 25_000_000
