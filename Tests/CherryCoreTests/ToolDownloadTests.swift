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

    func data(_ url: URL) async throws -> Data {
        if let failure { throw failure }
        #expect(url.absoluteString == "https://api.github.com/repos/openai/codex/releases/latest")
        var assets = [["name": asset, "browser_download_url": "https://example.invalid/\(asset)"]]
        if withChecksums { assets.append(["name": sumsName, "browser_download_url": "https://example.invalid/\(sumsName)"]) }
        return try JSONSerialization.data(withJSONObject: ["tag_name": "rust-v0.99.0", "assets": assets])
    }

    func file(_ url: URL, to: URL) async throws {
        if let failure { throw failure }
        let body = url.lastPathComponent == sumsName ? sumsLine : "archive bytes"
        try Data(body.utf8).write(to: to)
    }
}

/// Answers the checking commands and the extraction; chmod, cp, mv and rm run for real inside the temporary home.
private final class FakeRunner: CommandRunner, Sendable {
    let entries: [String]
    let versionWorks: Bool
    let quarantined: Bool
    private let recorded = Mutex<[[String]]>([])
    var commands: [[String]] { recorded.withLock { $0 } }

    init(entries: [String] = ["bin/", "bin/codex"], versionWorks: Bool = true, quarantined: Bool = true) {
        self.entries = entries; self.versionWorks = versionWorks; self.quarantined = quarantined
    }

    func run(_ args: [String], in dir: URL) -> CommandResult {
        recorded.withLock { $0.append(args) }
        let ok = CommandResult(status: 0, out: "", err: "")
        switch args.first {
        case "/usr/bin/shasum": return CommandResult(status: 0, out: "\(goodSum)  \(args.last!)\n", err: "")
        case "/usr/bin/tar" where args[1] == "-tzf": return CommandResult(status: 0, out: entries.joined(separator: "\n") + "\n", err: "")
        case "/usr/bin/tar":
            let into = URL(fileURLWithPath: args[args.count - 1])
            for entry in entries where !entry.hasSuffix("/") {
                let file = into.appendingPathComponent(entry)
                try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? Data("new codex".utf8).write(to: file)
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

private func temporaryHome() throws -> URL {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent("tool-download-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    return home
}

private func codexPath(_ home: URL) -> String { appToolsDirectory(home: home.path).appendingPathComponent("codex").path }

private func stagingIsEmpty(_ home: URL) -> Bool {
    let staging = appToolsRoot(home: home.path).appendingPathComponent(".staging").path
    return ((try? FileManager.default.contentsOfDirectory(atPath: staging)) ?? []).isEmpty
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
        let words = runner.commands.flatMap { $0 }
        #expect(!words.contains { $0.contains("sudo") || $0.contains("brew") || $0.contains("npm") })
        // Everything written stays inside the app's tools folder.
        let tools = appToolsRoot(home: home.path).path
        for command in runner.commands where ["/bin/mv", "/bin/cp", "/bin/rm", "/bin/chmod"].contains(command[0]) {
            #expect(command.dropFirst().filter { $0.hasPrefix("/") }.allSatisfy { $0.hasPrefix(tools + "/") }, "\(command)")
        }
        #expect(lines.withLock { $0 }.contains("tool download: codex checksum ok"))
        #expect(lines.withLock { $0 }.allSatisfy { $0.hasPrefix("tool download: codex ") })
    }

    @Test("recusa checksum errado") func refusesWrongChecksum() async throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let runner = FakeRunner()
        let downloader = FakeDownloader(sumsLine: "\(wrongSum)  \(asset)\n")
        let result = await installRelease(.codex, arch: "arm64", home: home, downloader: downloader, runner: runner)
        #expect(result == .failure(.downloadDamaged))
        #expect(!FileManager.default.fileExists(atPath: codexPath(home)))
        #expect(stagingIsEmpty(home))
        #expect(runner.index("/usr/bin/tar") == nil && runner.index("/usr/bin/xattr") == nil)
    }

    @Test("recusa caminho fora do staging") func refusesEntryOutsideStaging() async throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let runner = FakeRunner(entries: ["bin/codex", "../x"])
        let result = await installRelease(.codex, arch: "arm64", home: home, downloader: FakeDownloader(), runner: runner)
        #expect(result == .failure(.downloadDamaged))
        #expect(!FileManager.default.fileExists(atPath: codexPath(home)))
        #expect(stagingIsEmpty(home))
        #expect(runner.index("/usr/bin/tar", "-xzf") == nil)
        #expect(archiveEntryEscapes("/etc/passwd") && archiveEntryEscapes("a/../../b") && !archiveEntryEscapes("bin/codex"))
    }

    @Test("tira quarentena só depois de conferir") func quarantineAfterChecks() async throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let runner = FakeRunner()
        _ = await installRelease(.codex, arch: "arm64", home: home, downloader: FakeDownloader(), runner: runner)
        let sum = try #require(runner.index("/usr/bin/shasum"))
        let sign = try #require(runner.index("/usr/bin/codesign"))
        let remove = try #require(runner.index("/usr/bin/xattr", "-d"))
        #expect(sum < remove && sign < remove)
        #expect(runner.commands[remove].last!.hasSuffix("/bin/codex"))

        let wrong = FakeRunner()
        _ = await installRelease(.codex, arch: "arm64", home: home, downloader: FakeDownloader(sumsLine: "\(wrongSum)  \(asset)\n"), runner: wrong)
        #expect(wrong.index("/usr/bin/xattr") == nil)
    }

    @Test("volta o anterior se não roda") func restoresPreviousWhenItDoesNotRun() async throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        try FileManager.default.createDirectory(at: appToolsDirectory(home: home.path), withIntermediateDirectories: true)
        try Data("old codex".utf8).write(to: URL(fileURLWithPath: codexPath(home)))
        let result = await installRelease(.codex, arch: "arm64", home: home, downloader: FakeDownloader(), runner: FakeRunner(versionWorks: false))
        #expect(result == .failure(.installFailed))
        #expect(try String(contentsOfFile: codexPath(home), encoding: .utf8) == "old codex")
        #expect(!FileManager.default.fileExists(atPath: codexPath(home) + ".previous"))
        #expect(stagingIsEmpty(home))
    }

    @Test("sem rede vira offline") func offlineAndBusy() async throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let offline = await installRelease(
            .codex, arch: "arm64", home: home, downloader: FakeDownloader(failure: URLError(.notConnectedToInternet)), runner: FakeRunner()
        )
        #expect(offline == .failure(.offline))
        let busy = await installRelease(
            .codex, arch: "arm64", home: home, downloader: FakeDownloader(failure: ToolDownloadHTTPError(status: 403)), runner: FakeRunner()
        )
        #expect(busy == .failure(.serviceBusy))
        #expect(toolDownloadProblem(POSIXError(.ENOSPC)) == .noSpace)
        #expect(!FileManager.default.fileExists(atPath: codexPath(home)))
    }

    @Test("a signed release without checksums is trusted only through codesign") func signedWithoutChecksums() async throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let runner = FakeRunner()
        let result = await installRelease(.codex, arch: "arm64", home: home, downloader: FakeDownloader(withChecksums: false), runner: runner)
        #expect(result == .success(codexPath(home)))
        #expect(runner.index("/usr/bin/shasum") == nil)
        let sign = try #require(runner.index("/usr/bin/codesign"))
        #expect(runner.commands[sign].contains("--strict") && runner.commands[sign].contains { $0.contains("2DC432GLL2") })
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
