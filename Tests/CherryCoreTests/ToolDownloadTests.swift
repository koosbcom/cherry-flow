import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Synchronization
import Testing
@testable import CherryCore

private let asset = "codex-package-aarch64-apple-darwin.tar.gz"
private let sumsName = "codex-package_SHA256SUMS"
private let goodSum = String(repeating: "a", count: 64)
private let wrongSum = String(repeating: "b", count: 64)

/// Serves a fake release from memory: no network.
private struct FakeDownloader: ToolDownloader {
    var withChecksums = true
    var sumsLine = "\(goodSum)  \(asset)\n"
    var failure: Error?
    var modes: ModeLog?

    func data(_ url: URL) async throws -> Data {
        if let failure { throw failure }
        #expect(url.absoluteString == "https://api.github.com/repos/openai/codex/releases/latest")
        var assets = [["name": asset, "browser_download_url": "https://example.invalid/\(asset)"]]
        if withChecksums { assets.append(["name": sumsName, "browser_download_url": "https://example.invalid/\(sumsName)"]) }
        return try JSONSerialization.data(withJSONObject: ["tag_name": "rust-v0.99.0", "assets": assets])
    }

    func file(_ url: URL, to: URL) async throws {
        if let failure { throw failure }
        modes?.add(to.deletingLastPathComponent())
        let body = url.lastPathComponent == sumsName ? sumsLine : "archive bytes"
        try Data(body.utf8).write(to: to)
    }
}

/// The permissions of each folder a download was written into.
private final class ModeLog: @unchecked Sendable {
    private let lock = NSLock()
    private var seen: [Int] = []
    func add(_ folder: URL) {
        let mode = ((try? FileManager.default.attributesOfItem(atPath: folder.path))?[.posixPermissions] as? NSNumber)?.intValue ?? -1
        lock.withLock { seen.append(mode) }
    }
    var modes: [Int] { lock.withLock { seen } }
}

/// Answers the checking commands and the extraction; chmod, ln, cp, mv and rm run for real inside the temporary home.
private final class FakeRunner: CommandRunner, Sendable {
    let entries: [String]
    let versionWorks: Bool
    let quarantined: Bool
    /// Makes the extracted `bin` folder a link to this folder, as a hostile archive could.
    let binLink: URL?
    /// A canned answer that replaces the real command, chosen by its arguments.
    let override: @Sendable ([String]) -> CommandResult?
    private let recorded = Mutex<[[String]]>([])
    var commands: [[String]] { recorded.withLock { $0 } }

    init(
        entries: [String] = codexPackage, versionWorks: Bool = true, quarantined: Bool = true, binLink: URL? = nil,
        override: @escaping @Sendable ([String]) -> CommandResult? = { _ in nil }
    ) {
        self.entries = entries; self.versionWorks = versionWorks; self.quarantined = quarantined; self.binLink = binLink; self.override = override
    }

    func run(_ args: [String], in dir: URL) -> CommandResult {
        recorded.withLock { $0.append(args) }
        if let answer = override(args) { return answer }
        let ok = CommandResult(status: 0, out: "", err: "")
        switch args.first {
        case "/usr/bin/shasum": return CommandResult(status: 0, out: "\(goodSum)  \(args.last!)\n", err: "")
        case "/usr/bin/tar" where args[1] == "-tzf": return CommandResult(status: 0, out: entries.joined(separator: "\n") + "\n", err: "")
        case "/usr/bin/tar":
            let into = URL(fileURLWithPath: args[args.count - 1])
            if let binLink { try? FileManager.default.createSymbolicLink(at: into.appendingPathComponent("bin"), withDestinationURL: binLink) }
            for entry in entries where !entry.hasSuffix("/") {
                let file = into.appendingPathComponent(entry)
                try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? Data((entry == "bin/codex" ? "new codex" : entry).utf8).write(to: file)
                if entry.hasPrefix("bin/") || entry.hasPrefix("codex-path/") {
                    try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
                }
            }
            return ok
        case "/usr/bin/codesign": return ok
        case "/usr/bin/xattr" where args[1] == "-p": return CommandResult(status: quarantined ? 0 : 1, out: "", err: "")
        case "/usr/bin/xattr": return ok
        default:
            if args.last == "--version" { return CommandResult(status: versionWorks ? 0 : 1, out: "", err: "") }
            return ProcessRunner().run(args, in: dir)
        }
    }

    func index(_ program: String, _ second: String? = nil) -> Int? {
        commands.firstIndex { $0.first == program && (second == nil || $0.dropFirst().first == second) }
    }
}

/// The official package layout: the entry point with its helpers and resources.
private let codexPackage = ["codex-package.json", "bin/", "bin/codex", "bin/codex-code-mode-host", "bin/codex-exec-server", "codex-path/rg"]
private let diskFull = CommandResult(status: 1, out: "", err: "write error: No space left on device")

private func temporaryHome() throws -> URL {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent("tool-download-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    return home
}

private func codexPath(_ home: URL) -> String { appToolsDirectory(home: home.path).appendingPathComponent("codex").path }

/// Every file and link under `tools/`, relative to it, leaving out the lock folder (which only holds `<name>.lock`).
private func toolsFiles(_ home: URL) -> [String] {
    let tools = appToolsRoot(home: home.path)
    guard let walker = FileManager.default.enumerator(atPath: tools.path) else { return [] }
    return walker.compactMap { $0 as? String }.filter { relative in
        !relative.hasPrefix(".locks") && (try? FileManager.default.attributesOfItem(atPath: tools.appendingPathComponent(relative).path))?[.type] as? FileAttributeType != .typeDirectory
    }.sorted()
}

private func binNames(_ home: URL) -> [String] {
    ((try? FileManager.default.contentsOfDirectory(atPath: appToolsDirectory(home: home.path).path)) ?? []).sorted()
}

private func stagingIsEmpty(_ home: URL) -> Bool {
    let staging = appToolsRoot(home: home.path).appendingPathComponent(".staging").path
    return ((try? FileManager.default.contentsOfDirectory(atPath: staging)) ?? []).isEmpty
}

private func posixMode(_ path: String) -> Int? {
    ((try? FileManager.default.attributesOfItem(atPath: path))?[.posixPermissions] as? NSNumber)?.intValue
}

private func inode(_ path: String) -> Int? {
    ((try? FileManager.default.attributesOfItem(atPath: path))?[.systemFileNumber] as? NSNumber)?.intValue
}

/// `--version` fails only through the public entry: the candidate runs, then the entry does not.
private func entryFails(_ home: URL) -> @Sendable ([String]) -> CommandResult? {
    let entry = codexPath(home)
    return { $0.first == entry && $0.last == "--version" ? CommandResult(status: 1, out: "", err: "") : nil }
}

private func install(_ home: URL, _ runner: FakeRunner, _ downloader: FakeDownloader = FakeDownloader()) async -> Result<String, OnboardingProblem> {
    await installRelease(.codex, arch: "arm64", home: home, downloader: downloader, runner: runner)
}

@Suite struct ToolDownloadTests {
    @Test("instala com checksum certo") func installsWithRightChecksum() async throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let runner = FakeRunner()
        let lines = Mutex<[String]>([])
        let result = await installRelease(.codex, arch: "arm64", home: home, downloader: FakeDownloader(), runner: runner) { line in
            lines.withLock { $0.append(line) }
        }
        #expect(result == .success(codexPath(home)))
        #expect(FileManager.default.isExecutableFile(atPath: codexPath(home)))
        #expect(try String(contentsOfFile: codexPath(home), encoding: .utf8) == "new codex")
        #expect(stagingIsEmpty(home))
        #expect(binNames(home) == ["codex"])
        let words = runner.commands.flatMap { $0 }
        #expect(!words.contains { $0.contains("sudo") || $0.contains("brew") || $0.contains("npm") })
        // Everything written stays inside the app's tools folder.
        let tools = appToolsRoot(home: home.path).path
        for command in runner.commands where ["/bin/mv", "/bin/cp", "/bin/rm", "/bin/chmod", "/bin/ln"].contains(command[0]) {
            #expect(command.dropFirst().filter { $0.hasPrefix("/") }.allSatisfy { $0.hasPrefix(tools + "/") }, "\(command)")
        }
        #expect(lines.withLock { $0 }.contains("tool download: codex checksum ok"))
        #expect(lines.withLock { $0 }.allSatisfy { $0.hasPrefix("tool download: codex ") })
    }

    @Test("F1/F8 only the checked binary leaves the archive; extra executables stay behind") func onlyTheBinaryIsPublished() async throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let runner = FakeRunner()
        #expect(await install(home, runner) == .success(codexPath(home)))
        #expect(toolsFiles(home) == ["bin/codex"])
        #expect(FileManager.default.isExecutableFile(atPath: codexPath(home)))
        #expect(try FileManager.default.attributesOfItem(atPath: codexPath(home))[.type] as? FileAttributeType == .typeRegular)
        // Only the binary was signature-checked and moved; nothing else from the archive went anywhere.
        #expect(runner.commands.filter { $0.first == "/bin/mv" }.map { URL(fileURLWithPath: $0[2]).lastPathComponent } == ["codex"])
        #expect(runner.index("/bin/cp") == nil)
    }

    @Test("recusa checksum errado") func refusesWrongChecksum() async throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let runner = FakeRunner()
        let result = await install(home, runner, FakeDownloader(sumsLine: "\(wrongSum)  \(asset)\n"))
        #expect(result == .failure(.downloadDamaged))
        #expect(!FileManager.default.fileExists(atPath: codexPath(home)))
        #expect(stagingIsEmpty(home))
        #expect(runner.index("/usr/bin/tar") == nil && runner.index("/usr/bin/xattr") == nil)
    }

    @Test("recusa caminho fora do staging") func refusesEntryOutsideStaging() async throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let runner = FakeRunner(entries: ["bin/codex", "../x"])
        let result = await install(home, runner)
        #expect(result == .failure(.downloadDamaged))
        #expect(!FileManager.default.fileExists(atPath: codexPath(home)))
        #expect(stagingIsEmpty(home))
        #expect(runner.index("/usr/bin/tar", "-xzf") == nil)
        #expect(archiveEntryEscapes("/etc/passwd") && archiveEntryEscapes("a/../../b") && !archiveEntryEscapes("bin/codex"))
    }

    @Test("F4 a link inside the archive on the binary's path is refused") func refusesLinkedBinaryPath() async throws {
        let home = try temporaryHome(), elsewhere = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home); try? FileManager.default.removeItem(at: elsewhere) }
        let runner = FakeRunner(entries: ["bin/codex"], binLink: elsewhere)
        #expect(await install(home, runner) == .failure(.downloadDamaged))
        #expect(!FileManager.default.fileExists(atPath: codexPath(home)))
        #expect(runner.index("/usr/bin/codesign") == nil && runner.index("/usr/bin/xattr") == nil)
        #expect(stagingIsEmpty(home))
    }

    @Test("F4 a tools folder that is a link is refused and nothing is written through it") func refusesLinkedToolsFolder() async throws {
        let home = try temporaryHome(), elsewhere = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home); try? FileManager.default.removeItem(at: elsewhere) }
        let tools = appToolsRoot(home: home.path)
        try FileManager.default.createDirectory(at: tools.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: tools, withDestinationURL: elsewhere)
        let runner = FakeRunner()
        #expect(await install(home, runner) == .failure(.installFailed))
        #expect(try FileManager.default.contentsOfDirectory(atPath: elsewhere.path).isEmpty)
        #expect(runner.commands.isEmpty)
    }

    @Test("tira quarentena só depois de conferir") func quarantineAfterChecks() async throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let runner = FakeRunner()
        _ = await install(home, runner)
        let sum = try #require(runner.index("/usr/bin/shasum"))
        let sign = try #require(runner.index("/usr/bin/codesign"))
        let remove = try #require(runner.index("/usr/bin/xattr", "-d"))
        #expect(sum < remove && sign < remove)
        #expect(runner.commands[remove].last!.hasSuffix("/bin/codex"))

        let wrong = FakeRunner()
        _ = await install(home, wrong, FakeDownloader(sumsLine: "\(wrongSum)  \(asset)\n"))
        #expect(wrong.index("/usr/bin/xattr") == nil)
    }

    @Test("volta o anterior se não roda") func restoresPreviousWhenItDoesNotRun() async throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        try FileManager.default.createDirectory(at: appToolsDirectory(home: home.path), withIntermediateDirectories: true)
        let oldBytes = Data([0xCF, 0xFA, 0xED, 0xFE] + Array("old codex".utf8))
        try oldBytes.write(to: URL(fileURLWithPath: codexPath(home)))
        try FileManager.default.setAttributes([.posixPermissions: 0o751], ofItemAtPath: codexPath(home))
        let runner = FakeRunner(override: entryFails(home))
        let lines = Mutex<[String]>([])
        let result = await installRelease(.codex, arch: "arm64", home: home, downloader: FakeDownloader(), runner: runner) { line in
            lines.withLock { $0.append(line) }
        }
        #expect(result == .failure(.installFailed))
        // The swap happened and was undone: the entry is byte for byte the previous binary, with its mode.
        #expect(runner.commands.contains { $0.first == "/bin/mv" && $0.last == codexPath(home) && $0[2].hasSuffix("/bin/codex") && !$0[2].hasSuffix(".previous") })
        #expect(try Data(contentsOf: URL(fileURLWithPath: codexPath(home))) == oldBytes)
        #expect(posixMode(codexPath(home)) == 0o751)
        #expect(binNames(home) == ["codex"])
        #expect(stagingIsEmpty(home))
        #expect(lines.withLock { $0 }.contains("tool download: codex previous restored"))
    }

    @Test("F5 a rollback that fails is not logged as restored") func rollbackFailureIsReported() async throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        try FileManager.default.createDirectory(at: appToolsDirectory(home: home.path), withIntermediateDirectories: true)
        try Data("old codex".utf8).write(to: URL(fileURLWithPath: codexPath(home)))
        let entryFailure = entryFails(home)
        let runner = FakeRunner { args in
            if args.first == "/bin/mv" && args.dropFirst().contains(where: { $0.hasSuffix("/codex.previous") }) { return CommandResult(status: 1, out: "", err: "denied") }
            return entryFailure(args)
        }
        let lines = Mutex<[String]>([])
        let result = await installRelease(.codex, arch: "arm64", home: home, downloader: FakeDownloader(), runner: runner) { line in
            lines.withLock { $0.append(line) }
        }
        #expect(result == .failure(.installFailed))
        #expect(lines.withLock { $0 }.contains("tool download: codex rollback failed"))
        #expect(!lines.withLock { $0 }.contains { $0.contains("restored") })
        // The binary that failed is not left at the entry.
        let left = try? String(contentsOfFile: codexPath(home), encoding: .utf8)
        #expect(left != "new codex")
        #expect(!FileManager.default.fileExists(atPath: codexPath(home)))
    }

    @Test("F10 a folder at codex.previous is left untouched and nothing is copied into it") func previousFolderUntouched() async throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let bin = appToolsDirectory(home: home.path)
        try FileManager.default.createDirectory(at: bin.appendingPathComponent("codex.previous"), withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: bin.appendingPathComponent("codex.previous/note"))
        try Data("old codex".utf8).write(to: URL(fileURLWithPath: codexPath(home)))
        let number = inode(codexPath(home))
        let runner = FakeRunner()
        #expect(await install(home, runner) == .failure(.installFailed))
        #expect(try FileManager.default.contentsOfDirectory(atPath: bin.appendingPathComponent("codex.previous").path) == ["note"])
        #expect(try String(contentsOf: bin.appendingPathComponent("codex.previous/note"), encoding: .utf8) == "keep")
        #expect(runner.index("/bin/cp") == nil && runner.index("/bin/mv") == nil)
        #expect(inode(codexPath(home)) == number)
        #expect(try String(contentsOfFile: codexPath(home), encoding: .utf8) == "old codex")
        #expect(stagingIsEmpty(home))
    }

    @Test("F5 two installs of one tool at once never mix their swaps") func overlappingInstalls() async throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        async let first = install(home, FakeRunner())
        async let second = install(home, FakeRunner())
        let results = await [first, second]
        #expect(results == [.success(codexPath(home)), .success(codexPath(home))])
        #expect(binNames(home) == ["codex"])
        #expect(try String(contentsOfFile: codexPath(home), encoding: .utf8) == "new codex")
    }

    @Test("F5 --version failing in staging leaves the previous binary untouched") func candidateProbedFirst() async throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        try FileManager.default.createDirectory(at: appToolsDirectory(home: home.path), withIntermediateDirectories: true)
        try Data("old codex".utf8).write(to: URL(fileURLWithPath: codexPath(home)))
        let number = inode(codexPath(home))
        let runner = FakeRunner(versionWorks: false)
        let lines = Mutex<[String]>([])
        let result = await installRelease(.codex, arch: "arm64", home: home, downloader: FakeDownloader(), runner: runner) { line in
            lines.withLock { $0.append(line) }
        }
        #expect(result == .failure(.installFailed))
        #expect(inode(codexPath(home)) == number && binNames(home) == ["codex"])
        #expect(try String(contentsOfFile: codexPath(home), encoding: .utf8) == "old codex")
        #expect(runner.index("/bin/mv") == nil && runner.index("/bin/cp") == nil)
        #expect(!runner.commands.contains { $0.first == codexPath(home) })
        let probe = try #require(runner.commands.first { $0.last == "--version" })
        #expect(probe.first!.contains("/tools/.staging/"))
        #expect(lines.withLock { $0 }.contains("tool download: codex version failed, nothing changed"))
        #expect(stagingIsEmpty(home))
    }

    @Test("F4 a lock file that is a link is not followed") func lockLinkRefused() async throws {
        let home = try temporaryHome(), elsewhere = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home); try? FileManager.default.removeItem(at: elsewhere) }
        let locks = appToolsRoot(home: home.path).appendingPathComponent(".locks")
        try FileManager.default.createDirectory(at: locks, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: locks.appendingPathComponent("codex.lock"), withDestinationURL: elsewhere.appendingPathComponent("planted"))
        let runner = FakeRunner()
        #expect(await install(home, runner) == .failure(.installFailed))
        #expect(try FileManager.default.contentsOfDirectory(atPath: elsewhere.path).isEmpty)
        #expect(runner.commands.isEmpty && stagingIsEmpty(home))
    }

    @Test("F6 the download file is created new, never through a link, and keeps its errno") func downloadFileKeepsErrno() async throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let existing = home.appendingPathComponent("taken")
        try Data("x".utf8).write(to: existing)
        await #expect(throws: POSIXError(.EEXIST)) {
            try await URLSessionToolDownloader().file(URL(string: "https://example.invalid/a")!, to: existing)
        }
        #expect(toolDownloadProblem(POSIXError(.ENOSPC)) == .noSpace && toolDownloadProblem(POSIXError(.EDQUOT)) == .noSpace)
    }

    @Test("F9 the staging folder is private from the moment it exists") func stagingIsPrivate() async throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let modes = ModeLog()
        #expect(await install(home, FakeRunner(), FakeDownloader(modes: modes)) == .success(codexPath(home)))
        #expect(!modes.modes.isEmpty && modes.modes.allSatisfy { $0 == 0o700 })
        #expect(stagingIsEmpty(home))
    }

    @Test("sem rede vira offline") func offlineAndBusy() async throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        #expect(await install(home, FakeRunner(), FakeDownloader(failure: URLError(.notConnectedToInternet))) == .failure(.offline))
        #expect(await install(home, FakeRunner(), FakeDownloader(failure: ToolDownloadHTTPError(status: 403))) == .failure(.serviceBusy))
        #expect(toolDownloadProblem(POSIXError(.ENOSPC)) == .noSpace)
        #expect(!FileManager.default.fileExists(atPath: codexPath(home)))
    }

    @Test("F6 a full disk is reported as noSpace from a download, the extraction and the backup") func diskFullEverywhere() async throws {
        let underlying = URLError(.cannotWriteToFile, userInfo: [NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))])
        #expect(toolDownloadProblem(underlying) == .noSpace)
        #expect(toolDownloadProblem(CocoaError(.fileWriteOutOfSpace)) == .noSpace)

        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        #expect(await install(home, FakeRunner(), FakeDownloader(failure: underlying)) == .failure(.noSpace))
        let extraction = FakeRunner { $0.first == "/usr/bin/tar" && $0[1] == "-xzf" ? diskFull : nil }
        #expect(await install(home, extraction) == .failure(.noSpace))
        #expect(stagingIsEmpty(home))

        try FileManager.default.createDirectory(at: appToolsDirectory(home: home.path), withIntermediateDirectories: true)
        try Data("old codex".utf8).write(to: URL(fileURLWithPath: codexPath(home)))
        let number = inode(codexPath(home))
        let backup = FakeRunner { $0.first == "/bin/cp" ? diskFull : nil }
        #expect(await install(home, backup) == .failure(.noSpace))
        #expect(inode(codexPath(home)) == number && binNames(home) == ["codex"])
        #expect(try String(contentsOfFile: codexPath(home), encoding: .utf8) == "old codex")
    }

    @Test("F2 a signed release without checksums is trusted only through codesign with notarization") func signedWithoutChecksums() async throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let runner = FakeRunner()
        #expect(await install(home, runner, FakeDownloader(withChecksums: false)) == .success(codexPath(home)))
        #expect(runner.index("/usr/bin/shasum") == nil)
        let sign = try #require(runner.index("/usr/bin/codesign"))
        let requirement = try #require(runner.commands[sign].first { $0.hasPrefix("-R=") })
        #expect(runner.commands[sign].contains("--strict"))
        #expect(requirement == "-R=notarized and anchor apple generic and certificate leaf[subject.OU] = \"2DC432GLL2\"")
        #expect(sign < (runner.index("/usr/bin/xattr", "-d") ?? -1))

        let refused = FakeRunner { $0.first == "/usr/bin/codesign" ? CommandResult(status: 3, out: "", err: "") : nil }
        #expect(await install(home, refused, FakeDownloader(withChecksums: false)) == .failure(.downloadDamaged))
        #expect(refused.index("/usr/bin/xattr") == nil)
    }

    @Test("F3 the live downloader keeps no cookies, credentials or cache") func liveSessionIsCredentialFree() {
        let configuration = URLSessionToolDownloader.configuration()
        #expect(configuration.urlCredentialStorage == nil)
        #expect(configuration.httpCookieStorage == nil)
        #expect(configuration.httpShouldSetCookies == false)
        #expect(configuration.urlCache == nil)
    }

    @Test("every log line is listed as machine-read") func machineRead() throws {
        let file = packageRoot.appendingPathComponent("Tests/CherryCoreTests/Fixtures/machine-read/ToolDownload.txt")
        let listed = parseMachineRead(try String(contentsOf: file, encoding: .utf8))
        #expect(listed.missingReason == [])
        for step in ToolDownloadStep.allCases {
            #expect(listed.allowed.contains("tool download: %@ \(step.rawValue)"), "\(step)")
        }
        #expect(untranslatedSentences(in: try sourceLines("Sources/CherryCore/ToolDownload.swift"), allow: "ToolDownload") == [])
    }
}
