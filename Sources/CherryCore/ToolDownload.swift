import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// CF-572: the app downloads a tool's official release from GitHub, checks it, and only then exposes it as `tools/bin/<name>`.
// Every command goes through a `CommandRunner`; any failure leaves the installed tool as it was.

/// Fetches release metadata and artifacts. Tests pass a fake; nothing in the suite touches the network.
public protocol ToolDownloader: Sendable {
    func data(_ url: URL) async throws -> Data
    func file(_ url: URL, to: URL) async throws
}

/// So an install can return `Result<String, OnboardingProblem>`.
extension OnboardingProblem: Error {}

/// The server answered with a status outside 200…299.
public struct ToolDownloadHTTPError: Error, Equatable, Sendable {
    public let status: Int
    public init(status: Int) { self.status = status }
}

#if os(macOS) || os(Linux)
/// Downloads with a fresh ephemeral `URLSession` per call: no cookies, no stored credentials, no cache.
/// Files are streamed straight into the path given, never through the system's temporary folder.
public struct URLSessionToolDownloader: ToolDownloader {
    public init() {}

    static func configuration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCredentialStorage = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return configuration
    }

    public func data(_ url: URL) async throws -> Data {
        let session = URLSession(configuration: Self.configuration())
        defer { session.finishTasksAndInvalidate() }
        var request = URLRequest(url: url)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        let (data, response) = try await session.data(for: request)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw ToolDownloadHTTPError(status: http.statusCode)
        }
        return data
    }

    public func file(_ url: URL, to: URL) async throws {
        // A new file only, never through a link; the errno (a full disk among them) is thrown as is.
        let fd = open(to.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        let writer = StagingWriter(handle: handle)
        let session = URLSession(configuration: Self.configuration(), delegate: writer, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        try await writer.run(session.dataTask(with: URLRequest(url: url)))
    }
}

/// Writes each chunk to the staging file as it arrives; a write error (a full disk) cancels the transfer and is thrown as is.
private final class StagingWriter: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let handle: FileHandle
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?
    private var failure: Error?

    init(handle: FileHandle) { self.handle = handle }

    func run(_ task: URLSessionDataTask) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            lock.withLock { self.continuation = continuation }
            task.resume()
        }
    }

    private func remember(_ error: Error) { lock.withLock { if failure == nil { failure = error } } }

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            remember(ToolDownloadHTTPError(status: http.statusCode))
            completionHandler(.cancel)
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        do { try handle.write(contentsOf: data) } catch {
            remember(error)
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let (continuation, stored) = lock.withLock { () -> (CheckedContinuation<Void, Error>?, Error?) in
            defer { self.continuation = nil }
            return (self.continuation, failure)
        }
        if let problem = stored ?? error { continuation?.resume(throwing: problem) } else { continuation?.resume() }
    }
}
#endif

/// One line per step in the log, in English, naming the tool and never its output.
public enum ToolDownloadStep: String, CaseIterable, Sendable {
    case releaseFound = "release found"
    case downloaded = "downloaded"
    case checksumOK = "checksum ok"
    case checksumWrong = "checksum wrong"
    case noChecksumRefused = "no checksum, refused"
    case noChecksumSigned = "no checksum, checking signature"
    case archiveRefused = "archive refused"
    case extracted = "extracted"
    case signatureOK = "signature ok"
    case signatureFailed = "signature failed"
    case quarantineRemoved = "quarantine removed"
    case installed = "installed"
    case versionFailed = "version failed, previous restored"
    case restoreFailed = "version failed, previous not restored"
    case candidateFailed = "version failed, nothing changed"
    case foldersRefused = "tools folder refused"
    case failed = "failed"

    public func line(_ tool: ManagedTool) -> String { "tool download: \(tool.binary) \(rawValue)" }
}

/// The app's tools folder (`…/Cherry Flow/tools`), parent of `tools/bin`, `tools/packages` and `tools/.staging`.
func appToolsRoot(home: String) -> URL {
    appToolsDirectory(home: home).deletingLastPathComponent()
}

private struct GitHubRelease: Decodable {
    struct Asset: Decodable {
        let name: String
        let browser_download_url: URL
    }
    let tag_name: String
    let assets: [Asset]
}

/// Maps a download or file error to the problem the person sees. A full disk anywhere in the chain of
/// underlying errors wins, so a transfer that died writing to disk is not reported as a network problem.
func toolDownloadProblem(_ error: Error) -> OnboardingProblem {
    var current: NSError? = error as NSError
    while let ns = current {
        if ns.domain == NSPOSIXErrorDomain, OnboardingProblem.problem(posixErrno: Int32(ns.code)) == .noSpace { return .noSpace }
        if ns.domain == NSCocoaErrorDomain, ns.code == CocoaError.fileWriteOutOfSpace.rawValue { return .noSpace }
        current = ns.userInfo[NSUnderlyingErrorKey] as? NSError
    }
    if let http = error as? ToolDownloadHTTPError { return OnboardingProblem.problem(httpStatus: http.status) ?? .installFailed }
    if let url = error as? URLError { return OnboardingProblem.problem(urlErrorCode: url.code.rawValue) ?? .installFailed }
    if let posix = error as? POSIXError, let problem = OnboardingProblem.problem(posixErrno: posix.code.rawValue) { return problem }
    return .installFailed
}

/// `.noSpace` when a command failed because the disk is full (ENOSPC or EDQUOT in its message), else `otherwise`.
func commandProblem(_ result: CommandResult, otherwise: OnboardingProblem) -> OnboardingProblem {
    let text = result.err + result.out
    let full = ["No space left on device", "Disc quota exceeded", "Disk quota exceeded"].contains { text.contains($0) }
    return full ? .noSpace : otherwise
}

/// The SHA-256 a checksums file gives for `name` (`<hex>  <name>` or `<hex> *<name>`), lowercased.
func checksum(for name: String, in text: String) -> String? {
    for line in text.split(whereSeparator: \.isNewline) {
        let parts = line.split(maxSplits: 1, whereSeparator: { $0 == " " || $0 == "\t" })
        guard parts.count == 2 else { continue }
        var file = parts[1].trimmingCharacters(in: .whitespaces)
        if file.hasPrefix("*") { file.removeFirst() }
        if file == name, parts[0].count == 64 { return parts[0].lowercased() }
    }
    return nil
}

/// True when an archive entry would land outside the folder it is extracted into.
func archiveEntryEscapes(_ entry: String) -> Bool {
    entry.hasPrefix("/") || entry.split(separator: "/").contains("..")
}

/// The type of the item itself at `url`, never following a link in its last component.
private func itemType(_ url: URL) -> FileAttributeType? {
    (try? FileManager.default.attributesOfItem(atPath: url.path))?[.type] as? FileAttributeType
}

/// The item's inode, read without following a link: a rename keeps it, a copy does not.
private func itemNumber(_ url: URL) -> Int? {
    ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.systemFileNumber] as? NSNumber)?.intValue
}

/// True when `relative` below `base` names real folders and ends in a regular file, with no link anywhere on the way,
/// so the path that is checked is the file that runs.
func isPlainFile(_ relative: String, under base: URL) -> Bool {
    let parts = relative.split(separator: "/").map(String.init)
    guard !parts.isEmpty, !archiveEntryEscapes(relative) else { return false }
    var url = base
    for (index, part) in parts.enumerated() {
        url.appendPathComponent(part)
        let expected: FileAttributeType = index == parts.count - 1 ? .typeRegular : .typeDirectory
        guard itemType(url) == expected else { return false }
    }
    return true
}

/// Walks from `home` down to `folder`, creating what is missing one level at a time, and answers false as soon as
/// a level is not a real folder (a link, a file): nothing is ever created through a link, so no write leaves the tools folder.
func ensureRealFolders(_ folder: URL, home: URL, mode: Int? = nil) throws -> Bool {
    let fm = FileManager.default
    let base = home.standardizedFileURL.pathComponents
    let parts = folder.standardizedFileURL.pathComponents
    guard parts.count > base.count, Array(parts.prefix(base.count)) == base else { return false }
    var url = home.standardizedFileURL
    for part in parts.dropFirst(base.count) {
        url.appendPathComponent(part)
        // Another install may create the same folder at the same moment; what counts is what is there afterwards.
        if itemType(url) == nil {
            let attributes: [FileAttributeKey: Any]? = url == folder.standardizedFileURL ? mode.map { [.posixPermissions: $0] } : nil
            do { try fm.createDirectory(at: url, withIntermediateDirectories: false, attributes: attributes) } catch { if itemType(url) == nil { throw error } }
        }
        guard itemType(url) == .typeDirectory else { return false }
    }
    if let mode { try fm.setAttributes([.posixPermissions: mode], ofItemAtPath: folder.path) }
    return true
}

/// Every executable in a package (an execute bit or a Mach-O header), found without following links. Nil when a link
/// in the package resolves outside it.
func packageExecutables(_ package: URL) -> [URL]? {
    let fm = FileManager.default
    let inside = package.resolvingSymlinksInPath().path + "/"
    guard let walker = fm.enumerator(at: package, includingPropertiesForKeys: nil, options: []) else { return nil }
    var found: [URL] = []
    for case let url as URL in walker {
        switch itemType(url) {
        case .typeSymbolicLink?:
            guard url.resolvingSymlinksInPath().path.hasPrefix(inside) else { return nil }
            walker.skipDescendants()
        case .typeRegular?:
            let mode = ((try? fm.attributesOfItem(atPath: url.path))?[.posixPermissions] as? NSNumber)?.intValue ?? 0
            if mode & 0o111 != 0 || isMachO(url) { found.append(url) }
        default:
            continue
        }
    }
    return found.sorted { $0.path < $1.path }
}

private func isMachO(_ url: URL) -> Bool {
    guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
    defer { try? handle.close() }
    guard let head = try? handle.read(upToCount: 4), head.count == 4 else { return false }
    let magic = head.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
    return [0xFEEDFACE, 0xFEEDFACF, 0xCEFAEDFE, 0xCFFAEDFE, 0xCAFEBABE, 0xBEBAFECA].contains(magic)
}

/// An exclusive lock per tool, shared by every process, so two installs of one tool never swap at the same time.
private final class ToolLock {
    private let fd: Int32
    private init(fd: Int32) { self.fd = fd }
    deinit {
        _ = flock(fd, LOCK_UN)
        close(fd)
    }

    /// Opens the lock without following a link and only when it is a regular file; a full disk comes back as `.noSpace`.
    static func acquire(_ path: String, timeout: Duration = .seconds(900)) async -> Result<ToolLock, OnboardingProblem> {
        let fd = open(path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return .failure(OnboardingProblem.problem(posixErrno: errno) == .noSpace ? .noSpace : .installFailed) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            close(fd)
            return .failure(.installFailed)
        }
        let clock = ContinuousClock(), start = clock.now
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            guard clock.now - start < timeout, (try? await Task.sleep(for: .milliseconds(200))) != nil else {
                close(fd)
                return .failure(.installFailed)
            }
        }
        return .success(ToolLock(fd: fd))
    }
}

/// Downloads the latest GitHub release of `tool`, checks it, keeps the whole package in `tools/packages/<name>/<id>`
/// and points `tools/bin/<name>` at its binary. Returns the entry's path. Writes only inside the app's tools folder;
/// nothing changes when a step fails.
public func installRelease(
    _ tool: ManagedTool, arch: String, home: URL, downloader: some ToolDownloader, runner: some CommandRunner,
    log: @Sendable (String) -> Void = { _ in }
) async -> Result<String, OnboardingProblem> {
    guard case let .githubRelease(repo, assetArm64, assetX64, checksumAsset, binaryPath, trust) = toolSource(tool).install else {
        return .failure(.installFailed)
    }
    let arm64: Bool
    switch arch {
    case "arm64", "aarch64": arm64 = true
    case "x86_64", "amd64", "x64": arm64 = false
    default: return .failure(.installFailed)
    }
    let fm = FileManager.default
    let root = appToolsRoot(home: home.path)
    let bin = appToolsDirectory(home: home.path)
    let packages = root.appendingPathComponent("packages/\(tool.binary)", isDirectory: true)
    let stagingParent = root.appendingPathComponent(".staging", isDirectory: true)
    let locks = root.appendingPathComponent(".locks", isDirectory: true)
    let staging = stagingParent.appendingPathComponent(UUID().uuidString, isDirectory: true)
    func fail(_ problem: OnboardingProblem, _ step: ToolDownloadStep = .failed) -> Result<String, OnboardingProblem> {
        log(step.line(tool))
        return .failure(problem)
    }

    // Every folder written to is a real folder inside the tools folder; a link could send writes elsewhere.
    do {
        let real = try ensureRealFolders(bin, home: home)
            && ensureRealFolders(packages, home: home)
            && ensureRealFolders(locks, home: home, mode: 0o700)
            && ensureRealFolders(stagingParent, home: home, mode: 0o700)
        guard real else { return fail(.installFailed, .foldersRefused) }
    } catch {
        return fail(toolDownloadProblem(error))
    }
    // Created private in one call (no later chmod that could fail), and removed from the moment it exists.
    guard mkdir(staging.path, 0o700) == 0 else { return fail(toolDownloadProblem(POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO))) }
    defer { try? fm.removeItem(at: staging) }
    let lock: ToolLock
    switch await ToolLock.acquire(locks.appendingPathComponent("\(tool.binary).lock").path) {
    case .success(let acquired): lock = acquired
    case .failure(let problem): return fail(problem)
    }
    defer { withExtendedLifetime(lock) {} }

    // 1. The latest release, read without credentials.
    let release: GitHubRelease
    do {
        let data = try await downloader.data(URL(string: "https://api.github.com/repos/\(repo)/releases/latest")!)
        guard let decoded = try? JSONDecoder().decode(GitHubRelease.self, from: data) else { return fail(.installFailed) }
        release = decoded
    } catch {
        return fail(toolDownloadProblem(error))
    }
    let assetName = releaseName(arm64 ? assetArm64 : assetX64, tag: release.tag_name, arm64: arm64)
    guard !assetName.contains("/"), let asset = release.assets.first(where: { $0.name == assetName }) else { return fail(.installFailed) }
    let sums = checksumAsset.flatMap { template in
        release.assets.first { $0.name == releaseName(template, tag: release.tag_name, arm64: arm64) }
    }
    let signedBy: String? = if case let .notarized(teamID) = trust { teamID } else { nil }
    log(ToolDownloadStep.releaseFound.line(tool))

    // 2. Artifact and checksums into the private staging folder beside `tools/bin`, so later moves are renames.
    let artifact = staging.appendingPathComponent(assetName)
    var expected: String?
    do {
        if let sums {
            let sumsFile = staging.appendingPathComponent("checksums-\(UUID().uuidString)")
            try await downloader.file(sums.browser_download_url, to: sumsFile)
            expected = checksum(for: assetName, in: (try? String(contentsOf: sumsFile, encoding: .utf8)) ?? "")
        }
        // A release without a checksum is only trusted when the binary carries the vendor's signature and notarization.
        if expected == nil {
            guard signedBy != nil else { return fail(.installFailed, .noChecksumRefused) }
            log(ToolDownloadStep.noChecksumSigned.line(tool))
        }
        try await downloader.file(asset.browser_download_url, to: artifact)
    } catch {
        return fail(toolDownloadProblem(error))
    }
    log(ToolDownloadStep.downloaded.line(tool))

    // 3. SHA-256 against the release's own line for this artifact.
    if let expected {
        let sum = runner.run(["/usr/bin/shasum", "-a", "256", artifact.path], in: staging)
        let actual = sum.out.split(whereSeparator: { $0 == " " || $0.isNewline }).first.map { $0.lowercased() }
        guard sum.status == 0, actual == expected else { return fail(.downloadDamaged, .checksumWrong) }
        log(ToolDownloadStep.checksumOK.line(tool))
    }

    // 4. Extract inside staging, refusing any entry that points outside it.
    let extracted = staging.appendingPathComponent("extracted", isDirectory: true)
    let zip = assetName.hasSuffix(".zip")
    guard zip || assetName.hasSuffix(".tar.gz") || assetName.hasSuffix(".tgz") else { return fail(.installFailed) }
    let listing = runner.run(zip ? ["/usr/bin/zipinfo", "-1", artifact.path] : ["/usr/bin/tar", "-tzf", artifact.path], in: staging)
    guard listing.status == 0 else { return fail(.downloadDamaged) }
    let entries = listing.out.split(whereSeparator: \.isNewline).map(String.init)
    guard !entries.contains(where: archiveEntryEscapes) else { return fail(.downloadDamaged, .archiveRefused) }
    do { try fm.createDirectory(at: extracted, withIntermediateDirectories: true) } catch { return fail(toolDownloadProblem(error)) }
    let unpack = runner.run(
        zip ? ["/usr/bin/ditto", "-x", "-k", artifact.path, extracted.path] : ["/usr/bin/tar", "-xzf", artifact.path, "-C", extracted.path],
        in: staging
    )
    guard unpack.status == 0 else { return fail(commandProblem(unpack, otherwise: .downloadDamaged)) }
    let binaryRelative = releaseName(binaryPath, tag: release.tag_name, arm64: arm64)
    // No link anywhere on the binary's path: the file checked below is the file that runs.
    guard isPlainFile(binaryRelative, under: extracted) else { return fail(.downloadDamaged, .archiveRefused) }
    log(ToolDownloadStep.extracted.line(tool))

    // The whole package moves (a rename) to its own folder, so helpers beside the binary stay where the vendor put them.
    // Nothing points at it yet; it is removed again unless the swap below succeeds.
    let package = packages.appendingPathComponent(UUID().uuidString, isDirectory: true)
    let moved = runner.run(["/bin/mv", extracted.path, package.path], in: root)
    guard moved.status == 0 else { return fail(commandProblem(moved, otherwise: .installFailed)) }
    var keepPackage = false
    defer { if !keepPackage { try? fm.removeItem(at: package) } }
    let binary = package.appendingPathComponent(binaryRelative)
    guard isPlainFile(binaryRelative, under: package), let verifiedNumber = itemNumber(binary) else {
        return fail(.downloadDamaged, .archiveRefused)
    }

    // 5. The vendor's signature and Apple's notarization, when the source says the binary is notarized. Without a
    // checksum nothing else vouches for the rest of the package, so every executable in it must pass the same check,
    // and no link in it may lead outside it.
    if let teamID = signedBy {
        let requirement = "-R=notarized and anchor apple generic and certificate leaf[subject.OU] = \"\(teamID)\""
        var checked = [binary]
        if expected == nil {
            guard let found = packageExecutables(package) else { return fail(.downloadDamaged, .archiveRefused) }
            checked += found.filter { $0.path != binary.path }
        }
        for file in checked {
            guard runner.run(["/usr/bin/codesign", "--verify", "--strict", requirement, file.path], in: staging).status == 0 else {
                return fail(.downloadDamaged, .signatureFailed)
            }
        }
        log(ToolDownloadStep.signatureOK.line(tool))
    }

    // 6. Only now, with the file checked, is the quarantine flag removed, and only from this file.
    if runner.run(["/usr/bin/xattr", "-p", "com.apple.quarantine", binary.path], in: staging).status == 0 {
        guard runner.run(["/usr/bin/xattr", "-d", "com.apple.quarantine", binary.path], in: staging).status == 0 else {
            return fail(.installFailed)
        }
        log(ToolDownloadStep.quarantineRemoved.line(tool))
    }

    // 7. Swap the entry with a rename, keeping a copy of the exact current entry until the new one runs.
    let chmod = runner.run(["/bin/chmod", "755", binary.path], in: root)
    guard chmod.status == 0 else { return fail(commandProblem(chmod, otherwise: .installFailed)) }
    guard isPlainFile(binaryRelative, under: package), itemNumber(binary) == verifiedNumber else { return fail(.downloadDamaged, .archiveRefused) }
    // The new binary must run before anything public changes: a failure here leaves the entry untouched.
    guard runner.run([binary.path, "--version"], in: root).status == 0 else { return fail(.installFailed, .candidateFailed) }
    let entry = bin.appendingPathComponent(tool.binary)
    let token = UUID().uuidString
    let fresh = bin.appendingPathComponent(".\(tool.binary).\(token).new")
    let previous = bin.appendingPathComponent("\(tool.binary).previous-\(token)")
    let current = itemType(entry)
    // `mv` onto a link to a folder would move into that folder; only a file, a link or nothing may be replaced.
    if current == .typeSymbolicLink, (try? fm.destinationOfSymbolicLink(atPath: entry.path)).map({ itemType(URL(fileURLWithPath: $0, relativeTo: bin)) }) == .typeDirectory {
        return fail(.installFailed, .foldersRefused)
    }
    guard current == nil || current == .typeRegular || current == .typeSymbolicLink else { return fail(.installFailed, .foldersRefused) }
    let link = runner.run(["/bin/ln", "-s", binary.path, fresh.path], in: bin)
    guard link.status == 0 else { return fail(commandProblem(link, otherwise: .installFailed)) }
    var backupNumber: Int?
    if current != nil {
        let copy = runner.run(["/bin/cp", "-P", "-p", entry.path, previous.path], in: bin)
        backupNumber = itemNumber(previous)
        guard copy.status == 0, backupNumber != nil else {
            _ = runner.run(["/bin/rm", "-f", fresh.path, previous.path], in: bin)
            return fail(commandProblem(copy, otherwise: .installFailed))
        }
    }
    let swap = runner.run(["/bin/mv", "-f", fresh.path, entry.path], in: bin)
    guard swap.status == 0 else {
        _ = runner.run(["/bin/rm", "-f", fresh.path, previous.path], in: bin)
        return fail(commandProblem(swap, otherwise: .installFailed))
    }
    guard runner.run([entry.path, "--version"], in: bin).status == 0 else {
        // Restored only when the entry is the very backup again (same inode) and the backup name is gone.
        let restored: Bool
        if let backupNumber {
            restored = runner.run(["/bin/mv", "-f", previous.path, entry.path], in: bin).status == 0
                && itemNumber(entry) == backupNumber && itemType(previous) == nil
        } else {
            restored = runner.run(["/bin/rm", "-f", entry.path], in: bin).status == 0 && itemType(entry) == nil
        }
        // The new package stays when the entry still points at it, so the entry never dangles.
        if !restored, (try? fm.destinationOfSymbolicLink(atPath: entry.path)) == binary.path { keepPackage = true }
        return fail(.installFailed, restored ? .versionFailed : .restoreFailed)
    }
    keepPackage = true
    if current != nil { _ = runner.run(["/bin/rm", "-f", previous.path], in: bin) }
    // Older packages of this tool are no longer pointed at; the lock keeps another install from using them meanwhile.
    for old in (try? fm.contentsOfDirectory(at: packages, includingPropertiesForKeys: nil)) ?? [] where old.lastPathComponent != package.lastPathComponent {
        try? fm.removeItem(at: old)
    }
    log(ToolDownloadStep.installed.line(tool))
    return .success(entry.path)
}
