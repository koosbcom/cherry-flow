import Foundation
import Testing
@testable import CherryCore

private let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/test-environments")

private func tempDir() -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("env-tests-\(UUID().uuidString)", isDirectory: true)
    try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

/// A repo whose `.cherry/environment.json` is `json`.
private func repo(with json: String) -> URL {
    let root = tempDir()
    let cherry = root.appendingPathComponent(".cherry", isDirectory: true)
    try! FileManager.default.createDirectory(at: cherry, withIntermediateDirectories: true)
    try! Data(json.utf8).write(to: cherry.appendingPathComponent("environment.json"))
    return root
}

private func validJSON() -> [String: Any] {
    let data = try! Data(contentsOf: fixtures.appendingPathComponent("environment.json"))
    return try! JSONSerialization.jsonObject(with: data) as! [String: Any]
}

private func message(_ json: [String: Any]) -> String? {
    let text = String(data: try! JSONSerialization.data(withJSONObject: json), encoding: .utf8)!
    do { _ = try EnvironmentConfig.load(repoRoot: repo(with: text)); return nil } catch { return "\(error)" }
}

@Suite struct TestEnvironmentConfigTests {
    @Test("T1 environment.json keeps stacks in order")
    func stacksInOrder() throws {
        let root = repo(with: try String(contentsOf: fixtures.appendingPathComponent("environment.json"), encoding: .utf8))
        let config = try EnvironmentConfig.load(repoRoot: root)
        #expect(config.version == 1)
        #expect(config.region == "us-east-1")
        #expect(config.stacks.map(\.name) == ["network", "app"])
        #expect(config.stacks.map(\.path) == ["infra/network", "infra/app"])
        #expect(config.url == .init(stack: "app", output: "api_url"))
        #expect(config.functions == .init(stack: "app", output: "lambda_names"))
        #expect(config.load == .init(command: ["k6", "run", "load/smoke.js"], timeoutSeconds: 300))

        // The order is the file's, not alphabetical.
        var swapped = validJSON()
        swapped["stacks"] = [["name": "zeta", "path": "z"], ["name": "alpha", "path": "a"]]
        swapped["url"] = ["stack": "zeta", "output": "u"]
        swapped["functions"] = ["stack": "alpha", "output": "f"]
        let text = String(data: try JSONSerialization.data(withJSONObject: swapped), encoding: .utf8)!
        #expect(try EnvironmentConfig.load(repoRoot: repo(with: text)).stacks.map(\.name) == ["zeta", "alpha"])
    }

    @Test("T2 invalid environment.json is refused")
    func invalidRefused() throws {
        var noStacks = validJSON(); noStacks["stacks"] = [[String: String]]()
        var dotDot = validJSON(); dotDot["stacks"] = [["name": "network", "path": "infra/../../etc"], ["name": "app", "path": "infra/app"]]
        var absolute = validJSON(); absolute["stacks"] = [["name": "network", "path": "/etc/infra"], ["name": "app", "path": "infra/app"]]
        var version2 = validJSON(); version2["version"] = 2

        let messages = [noStacks, dotDot, absolute, version2].map(message)
        #expect(messages.allSatisfy { $0 != nil })
        #expect(Set(messages.compactMap { $0 }).count == 4)
        #expect(messages[0]?.contains("stacks is empty") == true)
        #expect(messages[1]?.contains("\"..\"") == true)
        #expect(messages[2]?.contains("absolute") == true)
        #expect(messages[3]?.contains("version 2 is not supported") == true)

        // Other refusals the later cards rely on: a missing file, broken JSON, a missing field and a dangling stack name.
        #expect(throws: EnvironmentError.self) { try EnvironmentConfig.load(repoRoot: tempDir()) }
        #expect(throws: EnvironmentError.self) { try EnvironmentConfig.load(repoRoot: repo(with: "{not json")) }
        var noLoad = validJSON(); noLoad.removeValue(forKey: "load")
        #expect(message(noLoad)?.contains("missing load") == true)
        var dangling = validJSON(); dangling["url"] = ["stack": "nope", "output": "u"]
        #expect(message(dangling)?.contains("url.stack") == true)
        var tilde = validJSON(); tilde["stacks"] = [["name": "network", "path": "~/infra"], ["name": "app", "path": "infra/app"]]
        #expect(message(tilde)?.contains("absolute") == true)
        var zero = validJSON(); zero["load"] = ["command": ["k6"], "timeoutSeconds": 0]
        #expect(message(zero)?.contains("timeoutSeconds") == true)
    }

    @Test("T3 sandboxes and record round trip")
    func sandboxesAndRecord() throws {
        let registry = try SandboxRegistry.load(from: fixtures.appendingPathComponent("sandboxes.json"))
        #expect(registry.sandboxes.map(\.name) == ["sandbox-a", "sandbox-b"])
        #expect(registry.sandbox(accountId: "444455556666")?.awsProfile == "sandbox-b")
        #expect(SandboxRegistry.defaultURL(home: URL(fileURLWithPath: "/Users/x")).path == "/Users/x/Library/Application Support/Cherry Flow/sandboxes.json")

        // A missing file is an empty list; an account id that is not 12 digits is refused.
        let dir = tempDir()
        #expect(try SandboxRegistry.load(from: dir.appendingPathComponent("sandboxes.json")).sandboxes.isEmpty)
        let bad = dir.appendingPathComponent("bad.json")
        try Data(#"{"sandboxes":[{"name":"s","accountId":"12345","awsProfile":"p"}]}"#.utf8).write(to: bad)
        #expect(throws: EnvironmentError.self) { try SandboxRegistry.load(from: bad) }

        let store = EnvironmentStore(root: dir)
        let record = EnvironmentRecord(repoRoot: "/w/shop", accountId: "111122223333", awsProfile: "sandbox-a", region: "us-east-1",
                                       workDir: "/tmp/work", appliedStacks: ["network"], status: .applying,
                                       createdAt: Date(timeIntervalSince1970: 1_800_000_000))
        #expect(record.id.wholeMatch(of: /env-[0-9a-f]{8}/) != nil)
        try store.save(record)
        let file = dir.appendingPathComponent("environments/\(record.id)/record.json")
        #expect(FileManager.default.fileExists(atPath: file.path))
        #expect(try store.load(id: record.id) == record)

        // Saving again replaces the file; list returns it once.
        var up = record; up.status = .up; up.appliedStacks = ["network", "app"]
        try store.save(up)
        #expect(try store.load(id: record.id) == up)
        #expect(store.list() == [up])

        // A broken record and a stray folder never hide the good one, and ids outside the format are refused.
        let broken = EnvironmentRecord.newID()
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("environments/\(broken)"), withIntermediateDirectories: true)
        try Data("{".utf8).write(to: dir.appendingPathComponent("environments/\(broken)/record.json"))
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("environments/notes"), withIntermediateDirectories: true)
        #expect(store.list() == [up])
        #expect(throws: EnvironmentError.self) { try store.load(id: broken) }
        #expect(throws: EnvironmentError.self) { try store.load(id: "../escape") }
        #expect(throws: EnvironmentError.self) { try store.load(id: "env-deadbeef") }
        #expect(EnvironmentStore(root: tempDir()).list().isEmpty)
    }
}
