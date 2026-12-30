import CherryCore
import Foundation
import Testing

@Suite(.ownThreads) struct CloneCLIEndToEndTests {
    @Test("S3 a CLI clona por tarefa, apaga após push e preserva trabalho não enviado")
    func taskCloneLifecycle() throws {
        let fixture = try CloneCLIFixture()
        let create = ["create", "--card", "T1", "--repo", "owner/x"]
        let remove = ["remove", "--card", "T1"]
        let first = try fixture.clone(create)
        let path = try #require(first.path)
        let checkout = URL(fileURLWithPath: path, isDirectory: true)
        #expect(first.status == "created")
        #expect(checkout.lastPathComponent == "cf-task-T1-owner-x")

        let sentFile = checkout.appendingPathComponent("sent.txt")
        let sent = Data("Ready to publish\n".utf8)
        try sent.write(to: sentFile)
        try fixture.git(["add", "sent.txt"], at: checkout)
        try fixture.git(["-c", "user.name=Fixture", "-c", "user.email=fixture@localhost", "commit", "-m", "Send work"], at: checkout)
        try fixture.git(["push", "origin", "HEAD:main"], at: checkout)
        let published = try fixture.gitOutput(["show", "main:sent.txt"], at: fixture.remote)
        #expect(Data(published.utf8) == sent)

        let cleaned = try fixture.clone(remove)
        #expect(cleaned.results == [.init(status: "removed", path: path)])
        #expect(cleaned.note == nil)
        #expect(!FileManager.default.fileExists(atPath: path))

        let second = try fixture.clone(create)
        #expect(second.status == "created")
        #expect(second.path == path)
        #expect(try Data(contentsOf: sentFile) == sent)
        let unsentFile = checkout.appendingPathComponent("work in progress.txt")
        let unsent = Data("Still being written\n".utf8)
        try unsent.write(to: unsentFile)

        // A worktree with a change of its own, and a log: neither would be left out as an unchanged copy.
        let scratch = checkout.appendingPathComponent(".cherry-scratch", isDirectory: true)
        func fillScratch() throws {
            try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false)
            try fixture.git(["worktree", "add", "-q", "-f", "--detach", ".cherry-scratch/base", "HEAD"], at: checkout)
            try Data("probe".utf8).write(to: scratch.appendingPathComponent("base/probe.txt"))
            try Data("log".utf8).write(to: scratch.appendingPathComponent("review.log"))
        }
        try fillScratch()

        let kept = try fixture.clone(remove)
        #expect(kept.results == [.init(status: "unsent", path: path)])
        let note = try #require(kept.note)
        #expect(note.contains(path))
        #expect(note.contains("work in progress.txt"))
        #expect(try Data(contentsOf: unsentFile) == unsent)
        #expect(!FileManager.default.fileExists(atPath: scratch.path), "a kept clone loses its copies and builds")

        try fillScratch()
        try FileManager.default.removeItem(at: unsentFile)
        #expect(try fixture.clone(remove).results == [.init(status: "removed", path: path)])
        let correction = try fixture.clone(create)
        #expect(correction.status == "created")
        #expect(correction.path == path)
        #expect(try Data(contentsOf: sentFile) == sent)
    }
}

private struct CloneReply: Decodable {
    struct Entry: Decodable, Equatable {
        let status: String
        let path: String
    }

    let status: String?
    let path: String?
    let results: [Entry]?
    let note: String?
}

private final class CloneCLIFixture {
    private let root: URL
    private let cli: URL
    private let runner = ProcessRunner(environment: [
        "PATH": "/usr/bin:/bin", "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_ALLOW_PROTOCOL": "file"
    ])
    var remote: URL { root.appendingPathComponent("fixture.git") }

    init() throws {
        let files = FileManager.default
        let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        var products = Bundle.allBundles.filter { $0.bundleURL.pathExtension == "xctest" }.map { $0.bundleURL.deletingLastPathComponent() }
        products.append(URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent())
        products.append(package.appendingPathComponent(".build/debug"))
        cli = try #require(products.map { $0.appendingPathComponent("cherry-flow") }
            .first { files.isExecutableFile(atPath: $0.path) }, "Run swift build to compile the real cherry-flow CLI")

        root = testTemp.appendingPathComponent("clone-cli-e2e-\(UUID())", isDirectory: true)
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        do {
            let gh = root.appendingPathComponent("gh")
            try files.copyItem(at: package.appendingPathComponent("kits/task-clone/fixtures/fake-gh.sh"), to: gh)
            try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: gh.path)
            try files.createSymbolicLink(at: root.appendingPathComponent("git"), withDestinationURL: gh)
            _ = try run([gh.path, "seed", "fixture"], in: root)
        } catch {
            try? files.removeItem(at: root)
            throw error
        }
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    func clone(_ args: [String]) throws -> CloneReply {
        let cloneRoot = root.appendingPathComponent("clones").path
        let output = try run([cli.path, "clone"] + args + ["--root", cloneRoot, "--tool-root", root.path], in: root)
        return try JSONDecoder().decode(CloneReply.self, from: Data(output.utf8))
    }

    func git(_ args: [String], at folder: URL) throws {
        _ = try gitOutput(args, at: folder)
    }

    func gitOutput(_ args: [String], at folder: URL) throws -> String {
        try run(["/usr/bin/git"] + args, in: folder)
    }

    private func run(_ command: [String], in folder: URL) throws -> String {
        let result = runner.run(command, in: folder)
        try #require(result.status == 0, Comment(rawValue: "\(command): \(result.out)\(result.err)"))
        return result.out
    }
}
