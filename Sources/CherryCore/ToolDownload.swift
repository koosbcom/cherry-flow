import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// CF-572: the app downloads a tool's official binary from its GitHub release, checks it, and only then puts it in
// `tools/bin`. Every command goes through a `CommandRunner`; any failure leaves the installed tool as it was.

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
/// Downloads with `URLSession`, without credentials.
public struct URLSessionToolDownloader: ToolDownloader {
    let session: URLSession
    public init(session: URLSession = .shared) { self.session = session }

    public func data(_ url: URL) async throws -> Data {
        var request = URLRequest(url: url)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        let (data, response) = try await session.data(for: request)
        try Self.check(response)
        return data
    }

    public func file(_ url: URL, to: URL) async throws {
        let request = URLRequest(url: url)
        #if os(macOS)
        let (temporary, response) = try await session.download(for: request)
        defer { try? FileManager.default.removeItem(at: temporary) }
        try Self.check(response)
        try FileManager.default.moveItem(at: temporary, to: to)
        #else
        let (data, response) = try await session.data(for: request)
        try Self.check(response)
        try data.write(to: to)
        #endif
    }

    private static func check(_ response: URLResponse) throws {
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw ToolDownloadHTTPError(status: http.statusCode)
        }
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
    case failed = "failed"

    public func line(_ tool: ManagedTool) -> String { "tool download: \(tool.binary) \(rawValue)" }
}

/// The app's tools folder (`…/Cherry Flow/tools`), parent of `tools/bin` and `tools/.staging`.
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

/// Maps a download or file error to the problem the person sees.
func toolDownloadProblem(_ error: Error) -> OnboardingProblem {
    if let http = error as? ToolDownloadHTTPError { return OnboardingProblem.problem(httpStatus: http.status) ?? .installFailed }
    if let url = error as? URLError { return OnboardingProblem.problem(urlErrorCode: url.code.rawValue) ?? .installFailed }
    var current: NSError? = error as NSError
    while let ns = current {
        if ns.domain == NSPOSIXErrorDomain, let problem = OnboardingProblem.problem(posixErrno: Int32(ns.code)) { return problem }
        if ns.domain == NSCocoaErrorDomain, ns.code == CocoaError.fileWriteOutOfSpace.rawValue { return .noSpace }
        current = ns.userInfo[NSUnderlyingErrorKey] as? NSError
    }
    return .installFailed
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

/// Downloads the latest GitHub release of `tool`, checks it, installs its binary as `tools/bin/<name>` and returns that path.
/// Writes only inside the app's tools folder; nothing changes when a step fails.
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
    let staging = root.appendingPathComponent(".staging/\(UUID().uuidString)", isDirectory: true)
    func fail(_ problem: OnboardingProblem, _ step: ToolDownloadStep = .failed) -> Result<String, OnboardingProblem> {
        log(step.line(tool))
        return .failure(problem)
    }
    defer { try? fm.removeItem(at: staging) }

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
    guard let asset = release.assets.first(where: { $0.name == assetName }) else { return fail(.installFailed) }
    let sums = checksumAsset.flatMap { template in
        release.assets.first { $0.name == releaseName(template, tag: release.tag_name, arm64: arm64) }
    }
    let signedBy: String? = if case let .notarized(teamID) = trust { teamID } else { nil }
    log(ToolDownloadStep.releaseFound.line(tool))

    // 2. Artifact and checksums into a private staging folder beside `tools/bin`, so the final move is a rename.
    let artifact = staging.appendingPathComponent(assetName)
    var expected: String?
    do {
        try fm.createDirectory(at: staging, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: staging.deletingLastPathComponent().path)
        if let sums {
            let sumsFile = staging.appendingPathComponent("checksums-\(UUID().uuidString)")
            try await downloader.file(sums.browser_download_url, to: sumsFile)
            expected = checksum(for: assetName, in: (try? String(contentsOf: sumsFile, encoding: .utf8)) ?? "")
        }
        // A release without a checksum is only trusted when the binary carries the vendor's signature.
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
    guard unpack.status == 0 else { return fail(.downloadDamaged) }
    let binaryRelative = releaseName(binaryPath, tag: release.tag_name, arm64: arm64)
    guard !archiveEntryEscapes(binaryRelative) else { return fail(.installFailed) }
    let binary = extracted.appendingPathComponent(binaryRelative)
    // A link inside the archive could still point elsewhere; the real file must sit inside the extracted folder.
    let resolved = binary.resolvingSymlinksInPath().path
    let inside = extracted.resolvingSymlinksInPath().path + "/"
    var isFolder: ObjCBool = false
    guard resolved.hasPrefix(inside), fm.fileExists(atPath: resolved, isDirectory: &isFolder), !isFolder.boolValue else {
        return fail(.downloadDamaged, .archiveRefused)
    }
    log(ToolDownloadStep.extracted.line(tool))

    // 5. The vendor's signature, when the source says the binary is signed and notarized.
    if let teamID = signedBy {
        let requirement = "-R=anchor apple generic and certificate leaf[subject.OU] = \"\(teamID)\""
        guard runner.run(["/usr/bin/codesign", "--verify", "--strict", requirement, binary.path], in: staging).status == 0 else {
            return fail(.downloadDamaged, .signatureFailed)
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

    // 7. Swap it in with a rename, keeping the current one until the new one runs.
    let target = bin.appendingPathComponent(tool.binary)
    let previous = bin.appendingPathComponent("\(tool.binary).previous")
    do { try fm.createDirectory(at: bin, withIntermediateDirectories: true) } catch { return fail(toolDownloadProblem(error)) }
    guard runner.run(["/bin/chmod", "755", binary.path], in: staging).status == 0 else { return fail(.installFailed) }
    let hadPrevious = fm.fileExists(atPath: target.path)
    if hadPrevious {
        guard runner.run(["/bin/cp", "-p", target.path, previous.path], in: bin).status == 0 else { return fail(.installFailed) }
    }
    guard runner.run(["/bin/mv", "-f", binary.path, target.path], in: bin).status == 0 else {
        if hadPrevious { _ = runner.run(["/bin/rm", "-f", previous.path], in: bin) }
        return fail(.installFailed)
    }
    guard runner.run([target.path, "--version"], in: bin).status == 0 else {
        _ = runner.run(hadPrevious ? ["/bin/mv", "-f", previous.path, target.path] : ["/bin/rm", "-f", target.path], in: bin)
        return fail(.installFailed, .versionFailed)
    }
    if hadPrevious { _ = runner.run(["/bin/rm", "-f", previous.path], in: bin) }
    log(ToolDownloadStep.installed.line(tool))
    return .success(target.path)
}
