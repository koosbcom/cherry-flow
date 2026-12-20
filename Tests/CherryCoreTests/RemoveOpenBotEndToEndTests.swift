import CherryCore
import Foundation
import Testing

/// True when `name` is an executable file in some PATH entry.
private func onPath(_ name: String) -> Bool {
    (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").contains {
        FileManager.default.isExecutableFile(atPath: "\($0)/\(name)")
    }
}

/// S1-S5 of the remove-openbot spec: the whole kit runs in a fake HOME (fake launchctl and security, no network),
/// then the app's code reads the result. The kit side lives in kits/remove-openbot/test/e2e.sh.
@Suite(.enabled(if: onPath("bash") && onPath("node")))
struct RemoveOpenBotEndToEndTests {
    static let kit = packageRoot.appendingPathComponent("kits/remove-openbot")

    /// What one scenario left behind: its fake HOME (kept until `done`) and the files e2e.sh wrote.
    struct Run {
        let root: URL, out: URL, home: URL
        func text(_ name: String) -> String { (try? String(contentsOf: out.appendingPathComponent(name), encoding: .utf8)) ?? "" }
        func line(_ name: String) -> String { text(name).trimmingCharacters(in: .whitespacesAndNewlines) }
        var newd: URL { home.appendingPathComponent("Library/Application Support/Cherry Flow/dispatcher") }
        func done() { try? FileManager.default.removeItem(at: root) }
    }

    /// Runs one scenario with TMPDIR in a fresh folder whose path has a space and a quote, so the tree has both.
    static func run(_ scenario: String) throws -> Run {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cf e2e it's \(scenario) \(UUID().uuidString)")
        let tmp = root.appendingPathComponent("tmp dir"), out = root.appendingPathComponent("out")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        p.arguments = ["bash", kit.appendingPathComponent("test/e2e.sh").path, scenario, out.path]
        var env = ProcessInfo.processInfo.environment
        env["TMPDIR"] = tmp.path
        p.environment = env
        let log = root.appendingPathComponent("e2e.log")
        FileManager.default.createFile(atPath: log.path, contents: nil)
        let handle = try FileHandle(forWritingTo: log)
        p.standardOutput = handle; p.standardError = handle
        try p.run(); p.waitUntilExit()
        try handle.close()
        let shown = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
        guard p.terminationStatus == 0 else {
            try? FileManager.default.removeItem(at: root)
            throw E2EFailure(message: "e2e.sh \(scenario) exited \(p.terminationStatus):\n\(shown)")
        }
        let home = (try String(contentsOf: out.appendingPathComponent("home"), encoding: .utf8)).trimmingCharacters(in: .newlines)
        return Run(root: root, out: out, home: URL(fileURLWithPath: home))
    }

    struct E2EFailure: Error, CustomStringConvertible { let message: String; var description: String { message } }

    /// One shell word, the way the dispatcher's shq writes it.
    static func shq(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    /// The `at` of each events.jsonl line after the first `skip`, in ms.
    static func eventTimes(_ file: URL, after skip: Int) throws -> [(ms: Double, line: String)] {
        let lines = try String(contentsOf: file, encoding: .utf8).split(separator: "\n").map(String.init)
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return lines.dropFirst(skip).compactMap { line in
            guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let at = obj["at"] as? String, let d = iso.date(from: at) else { return nil }
            return (d.timeIntervalSince1970 * 1000, line)
        }
    }

    @Test("S1 apply ends ON with the new job running and new events in the new folder") func s1() throws {
        let r = try Self.run("S1")
        defer { r.done() }
        #expect(r.line("apply.rc") == "0", "\(r.text("apply.out"))")
        #expect(r.text("status.out").split(separator: "\n").first == "ON", "\(r.text("status.out"))")
        #expect(r.line("new-label.rc") == "0")
        #expect(r.text("new-label.out").contains("state = running"), "\(r.text("new-label.out"))")
        #expect(r.line("old-label.rc") != "0", "the old label is still loaded: \(r.text("old-label.out"))")
        let swap = try #require(Double(r.line("swap-ms"))), before = try #require(Int(r.line("events-before")))
        let fresh = try Self.eventTimes(r.newd.appendingPathComponent("events.jsonl"), after: before).filter { $0.ms > swap }
        #expect(!fresh.isEmpty, "no event in the new folder after the swap")
        // The old path is only a link now: the events the new job wrote are in the new folder itself.
        let oldd = r.home.appendingPathComponent("OpenBot/scripts/dispatcher").path
        #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: oldd)) != nil)
    }

    @Test("S2 the app resolves the old stored folder to the new one and reads phases from it") func s2() throws {
        let r = try Self.run("S2")
        defer { r.done() }
        #expect(r.text("status.out").split(separator: "\n").first == "ON", "\(r.text("status.out"))")
        let standard = r.home.appendingPathComponent("Library/Application Support/Cherry Flow/dispatcher").path
        let resolved = DispatcherFolder.resolve(stored: r.home.appendingPathComponent("OpenBot/scripts/dispatcher").path, home: r.home)
        #expect(resolved.folder == standard)
        #expect(resolved.rewrite)
        #expect(DispatcherFolder.standard(home: r.home) == standard)
        let state = try loadState(Data(contentsOf: URL(fileURLWithPath: resolved.folder).appendingPathComponent("state.json")))
        #expect(state["EX-101"]?.phase == .building)
        #expect(state["EX-102"]?.phase == .verifying)
    }

    @Test("S3 the builder prompt carries both helper commands quoted at the new path") func s3() throws {
        let r = try Self.run("S3")
        defer { r.done() }
        struct Prompt: Decodable { var builder: String; var worktree: String }
        let p = try JSONDecoder().decode(Prompt.self, from: Data(r.text("prompt.json").utf8))
        let graphify = Self.shq(r.newd.appendingPathComponent("bin/graphify-card.sh").path) + " " + p.worktree
        #expect(p.builder.contains(graphify), "builder prompt lacks \(graphify)")
        let slotRun = "\"$HOME/Library/Application Support/Cherry Flow/dispatcher/bin/slot-run.sh\""
        let builderMd = try String(contentsOf: r.newd.appendingPathComponent("prompts/builder.md"), encoding: .utf8)
        #expect(builderMd.contains(slotRun))
        #expect(p.builder.contains(slotRun))
        // The command as the prompt writes it, with `true` for <command>, run by sh with this HOME.
        let line = try #require(builderMd.split(separator: "\n").first { $0.contains(slotRun) })
        let cmd = try #require(line.components(separatedBy: "`").first { $0.contains(slotRun) })
        let sh = Process()
        sh.executableURL = URL(fileURLWithPath: "/bin/sh")
        sh.arguments = ["-c", cmd.replacingOccurrences(of: "<command>", with: "true")]
        var env = ProcessInfo.processInfo.environment
        env["HOME"] = r.home.path
        sh.environment = env
        try sh.run(); sh.waitUntilExit()
        #expect(sh.terminationStatus == 0, "\(cmd)")
    }

    @Test("S4 test-mock passes and undo returns to OFF with the old job back") func s4() throws {
        let r = try Self.run("S4")
        defer { r.done() }
        #expect(r.line("test-mock.rc") == "0")
        #expect(r.text("test-mock.out").contains("all steps passed"), "\(r.text("test-mock.out").suffix(2000))")
        #expect(r.text("status.out").split(separator: "\n").first == "ON", "\(r.text("status.out"))")
        #expect(r.line("undo.rc") == "0", "\(r.text("undo.out"))")
        let status = r.text("status-after-undo.out").split(separator: "\n").map(String.init)
        #expect(status.first == "OFF", "\(status)")
        #expect(r.text("old-label.out").contains("state = running"), "\(r.text("old-label.out"))")
        #expect(r.line("new-label.rc") != "0", "the new label is still loaded")
        let backups = r.home.appendingPathComponent("Library/Application Support/Cherry Flow/backups")
        let names = (try? FileManager.default.contentsOfDirectory(atPath: backups.path)) ?? []
        let backup = try #require(names.filter { $0.hasPrefix("remove-openbot-") }.max(), "\(names)")
        // The backup is named after the day apply ran; status gives that day plus 7.
        let stamp = backup.dropFirst("remove-openbot-".count).filter(\.isNumber).prefix(8)
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = try #require(TimeZone(identifier: "UTC"))
        let f = DateFormatter()
        f.calendar = utc; f.timeZone = utc.timeZone; f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyyMMdd"
        let day = try #require(f.date(from: String(stamp)))
        f.dateFormat = "yyyy-MM-dd"
        let until = f.string(from: try #require(utc.date(byAdding: .day, value: 7, to: day)))
        #expect(status.contains("undo available until \(until)"), "\(status)")
    }

    @Test("S5 retire-trello after the date leaves config.json without keychain and B1 green") func s5() throws {
        let r = try Self.run("S5")
        defer { r.done() }
        #expect(r.line("retire-trello.rc") == "0", "\(r.text("retire-trello.out"))")
        let config = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: r.newd.appendingPathComponent("config.json"))) as? [String: Any])
        #expect(config["keychain"] == nil)
        #expect((config["store"] as? [String: Any])?["kind"] as? String == "cherry")
        #expect(r.text("new-label.out").contains("state = running"), "\(r.text("new-label.out"))")
        let before = try #require(Int(r.line("events-before-retire")))
        let after = try Self.eventTimes(r.newd.appendingPathComponent("events.jsonl"), after: before)
        #expect(after.contains { $0.line.contains("\"kind\":\"tick\"") && $0.line.contains("\"store\":\"cherry\"") }, "no tick on cherry after retire-trello")
        // retire-trello only looks the item up; it never asks for the value.
        for call in r.text("security.log").split(separator: "\n") {
            #expect(call.hasPrefix("[\"find-generic-password\","), "\(call)")
            #expect(!call.contains("\"-w\"") && !call.contains("\"-g\""), "\(call)")
        }
        #expect(r.line("b1.rc") == "0", "\(r.text("b1.out"))")
        #expect(r.text("b1.out").contains("pass 1"), "\(r.text("b1.out"))")
        // The one name B1 lets through is ~/OpenBot/Shared/, and it is the only one left in the files B1 reads.
        var hits: [String] = []
        let files = ["dispatcher.mjs", "card-tokens.mjs", "install.sh", "README.md", "config.json"].map { r.newd.appendingPathComponent($0) }
            + ["lib", "prompts", "bin"].flatMap { dir -> [URL] in
                let d = r.newd.appendingPathComponent(dir)
                return ((try? FileManager.default.contentsOfDirectory(atPath: d.path)) ?? []).map { d.appendingPathComponent($0) }
            }
        for file in files {
            guard let text = try? String(contentsOf: file, encoding: .utf8) else { continue }
            hits += text.split(separator: "\n").map(String.init).filter { $0.range(of: "openbot", options: .caseInsensitive) != nil }
        }
        #expect(!hits.isEmpty, "the fixture's ~/OpenBot/Shared/ line is gone")
        #expect(hits.allSatisfy { $0.contains("~/OpenBot/Shared/") }, "\(hits)")
    }
}
