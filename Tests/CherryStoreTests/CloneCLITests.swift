import CherryCore
import CherryStore
import Foundation
import Testing

@Suite struct CloneCLITests {
    @Test func createReportsWriteAndReadPathsAndReusesThem() throws {
        let fixture = try CloneCLIFixture()
        defer { fixture.cleanUp() }
        let args = ["create", "--card", "CARD-42", "--repo", "example/work", "--read", "example/docs", "--read", "example/info"]
        let expectedReads = [
            "example/docs": fixture.root.appendingPathComponent("cf-read-CARD-42-example-docs").path,
            "example/info": fixture.root.appendingPathComponent("cf-read-CARD-42-example-info").path
        ]
        for status in ["created", "reused"] {
            let result = fixture.run(args)
            #expect(result.code == 0)
            let json = try decode(result.output)
            #expect(json["status"] as? String == status)
            #expect(json["path"] as? String == fixture.root.appendingPathComponent("cf-task-CARD-42-example-work").path)
            #expect(json["read"] as? [String: String] == expectedReads)
            #expect((json["issues"] as? [String])?.isEmpty == true)
        }
    }

    @Test func createFailsWhenWriteCloneFailsButReportsMissingReadsOnSuccess() throws {
        let fixture = try CloneCLIFixture()
        defer { fixture.cleanUp() }
        let failed = fixture.run(["create", "--card", "CARD-42", "--repo", "example/unavailable"])
        #expect(failed.code == 1)
        let failedJSON = try decode(failed.output)
        #expect(failedJSON["status"] as? String == "failed")
        #expect(failedJSON["path"] is NSNull)
        #expect((failedJSON["issues"] as? [String])?.isEmpty == false)

        let partial = fixture.run(["create", "--card", "CARD-42", "--repo", "example/work", "--read", "example/unavailable"])
        #expect(partial.code == 0)
        let partialJSON = try decode(partial.output)
        #expect(partialJSON["status"] as? String == "created")
        #expect((partialJSON["read"] as? [String: String])?.isEmpty == true)
        #expect((partialJSON["issues"] as? [String])?.first?.contains("example/unavailable") == true)
    }

    @Test func preflightWarningAppearsOnceAcrossBothClones() throws {
        let fixture = try CloneCLIFixture()
        defer { fixture.cleanUp() }
        let result = fixture.run(["create", "--card", "CARD-42", "--repo", "example/work", "--read", "example/docs"]) { command, timeout in
            if command.arguments == ["--version"] { return cloneCommandResult("git version 2.49.0") }
            return fakeClone(command, timeout)
        }
        #expect(result.code == 0)
        let json = try decode(result.output)
        #expect(json["issues"] as? [String] == [ClonePreflightIssue.oldGit("2.49.0").message])
    }

    @Test func slashInCardOrRunIDIsWrongUse() throws {
        let fixture = try CloneCLIFixture()
        defer { fixture.cleanUp() }
        for args in [
            ["create", "--card", "CARD/42", "--repo", "example/work"],
            ["create", "--card", "CARD-42", "--repo", "example/work", "--run", "../outside"],
            ["remove", "--card", "CARD/42"],
            ["sweep", "--keep", "CARD/42"]
        ] {
            #expect(fixture.run(args).code == 2)
        }
    }

    @Test func removeKeepsDirtyWriteAndRemovesCleanRead() throws {
        let fixture = try CloneCLIFixture()
        defer { fixture.cleanUp() }
        let write = try fixture.makeClone("cf-task-CARD-42-example-work", dirty: true)
        let read = try fixture.makeClone("cf-read-CARD-42-example-docs")
        let other = try fixture.makeClone("cf-task-CARD-420-example-work")
        let result = fixture.run(["remove", "--card", "CARD-42"])
        #expect(result.code == 0)
        let json = try decode(result.output)
        #expect((json["note"] as? String)?.contains("draft.txt") == true)
        #expect((json["results"] as? [[String: Any]])?.count == 2)
        #expect(FileManager.default.fileExists(atPath: write.path))
        #expect(!FileManager.default.fileExists(atPath: read.path))
        #expect(FileManager.default.fileExists(atPath: other.path))
    }

    @Test("a read-only clone that cannot be removed leaves the card's own clone for the next try")
    func failedReadKeepsTaskClone() throws {
        let fixture = try CloneCLIFixture()
        defer { fixture.cleanUp() }
        let work = try fixture.makeClone("cf-task-CARD-42-example-work")
        let read = try fixture.makeClone("cf-read-CARD-42-example-docs")
        let blocker = read.appendingPathComponent("broken")
        try Data().write(to: blocker)
        let failed = fixture.run(["remove", "--card", "CARD-42"])
        #expect(failed.code == 1)
        let statuses = try (decode(failed.output)["results"] as? [[String: Any]])?.map { $0["status"] as? String }
        #expect(statuses == ["failed"])
        #expect(FileManager.default.fileExists(atPath: work.path))

        try FileManager.default.removeItem(at: blocker)
        #expect(fixture.run(["remove", "--card", "CARD-42"]).code == 0)
        #expect(!FileManager.default.fileExists(atPath: work.path) && !FileManager.default.fileExists(atPath: read.path))
    }

    @Test func sweepKeepsActiveCardsAndSessionClones() throws {
        let fixture = try CloneCLIFixture()
        defer { fixture.cleanUp() }
        let keptWrite = try fixture.makeClone("cf-task-CARD-42-example-work")
        let keptRead = try fixture.makeClone("cf-read-CARD-43-example-docs")
        let chat = try fixture.makeClone("cf-chat-session-example-work")
        let expired = try fixture.makeClone("cf-task-CARD-420-example-work")
        let result = fixture.run(["sweep", "--keep", "CARD-42", "--keep", "CARD-43"])
        #expect(result.code == 0)
        let json = try decode(result.output)
        #expect(json["note"] is NSNull)
        #expect((json["results"] as? [[String: Any]])?.first?["path"] as? String == expired.path)
        for folder in [keptWrite, keptRead, chat] {
            #expect(FileManager.default.fileExists(atPath: folder.path))
        }
        #expect(!FileManager.default.fileExists(atPath: expired.path))
    }

    private func decode(_ output: String) throws -> [String: Any] {
        #expect(output.split(whereSeparator: \.isNewline).count == 1)
        return try #require(JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any])
    }
}

private struct CloneCLIFixture {
    let folder: URL
    let root: URL
    let tools: ToolPaths

    init() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        root = folder.appendingPathComponent("clone root")
        let bin = folder.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        for name in ["git", "gh"] {
            let file = bin.appendingPathComponent(name)
            try Data().write(to: file)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
        }
        tools = ToolPaths(roots: [bin.path])
    }

    func cleanUp() { try? FileManager.default.removeItem(at: folder) }

    func makeClone(_ name: String, dirty: Bool = false) throws -> URL {
        let path = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: path.appendingPathComponent(".git"), withIntermediateDirectories: true)
        if dirty { try Data().write(to: path.appendingPathComponent("draft.txt")) }
        return path
    }

    func run(_ args: [String], cloneRunner: CloneRunner = fakeClone) -> (code: Int32, output: String) {
        runCloneCommand(["clone"] + args + ["--root", root.path], tools: tools, cloneRunner: cloneRunner, removalRunner: FakeCloneRemovalRunner())
    }
}

private func fakeClone(_ command: CloneCommand, _: TimeInterval) -> CommandResult? {
    let args = command.arguments
    switch Array(args.prefix(2)) {
    case ["auth", "status"]: return cloneCommandResult()
    case ["config", "--get-urlmatch"]: return cloneCommandResult("!gh auth git-credential")
    case ["--version"]: return cloneCommandResult("git version 2.50.1")
    case ["repo", "clone"]:
        guard args[2] != "example/unavailable" else { return CommandResult(status: 1, out: "", err: "") }
        let dir = URL(fileURLWithPath: args[3])
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data(args[2].utf8).write(to: dir.appendingPathComponent("repo"))
            return cloneCommandResult()
        } catch { return nil }
    default:
        guard args.first == "-C" else { return nil }
        if args.last == "--show-toplevel" { return cloneCommandResult(args[1]) }
        let file = URL(fileURLWithPath: args[1]).appendingPathComponent("repo")
        guard let repo = try? String(contentsOf: file, encoding: .utf8) else { return nil }
        return cloneCommandResult("https://github.com/\(repo).git")
    }
}

private struct FakeCloneRemovalRunner: CommandRunner {
    func run(_ args: [String], in dir: URL) -> CommandResult {
        if FileManager.default.fileExists(atPath: dir.appendingPathComponent("broken").path) { return CommandResult(status: 1, out: "", err: "") }
        let dirty = FileManager.default.fileExists(atPath: dir.appendingPathComponent("draft.txt").path)
        return cloneCommandResult(dirty && args.contains("status") ? "?? draft.txt\0" : "")
    }
}

private func cloneCommandResult(_ out: String = "") -> CommandResult {
    CommandResult(status: 0, out: out, err: "")
}
