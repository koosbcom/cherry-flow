import Foundation
import Testing
@testable import CherryCore

@Suite struct InterviewerWaitTests {
    private func thread(_ requests: String) -> Data {
        Data("""
        {"projection": {"turnItems": [{"role": "user", "text": "Hello"}], "runs": [{"status": "waiting"}], "runtimeRequests": \(requests)}}
        """.utf8)
    }

    @Test("A run waiting for an approval reads as working and says what it waits for")
    func approvalWaits() throws {
        let t = try #require(decodeTalk(thread(#"[{"kind": "approval", "status": "pending"}]"#)))
        #expect(t.working)
        #expect(t.waitingFor == "an approval")
    }

    @Test("A pending question is 'an answer'; answered requests are not waited for")
    func questionAndAnswered() throws {
        #expect(try #require(decodeTalk(thread(#"[{"kind": "user_input", "status": "pending"}]"#))).waitingFor == "an answer")
        #expect(try #require(decodeTalk(thread(#"[{"kind": "approval", "status": "resolved"}]"#))).waitingFor == nil)
        #expect(try #require(decodeTalk(thread("[]"))).waitingFor == nil)
    }

    @Test("Detection keeps the start of README and AGENTS.md, and the interviewer gets them without opening files")
    func excerptsReachThePrompt() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("excerpts-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try "# Orchard\nA board for orchard tasks.".write(to: dir.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        try String(repeating: "x", count: 4000).write(to: dir.appendingPathComponent("AGENTS.md"), atomically: true, encoding: .utf8)
        let ex = try #require(projectExcerpts(dir, files: ["README.md", "AGENTS.md", ".env"]))
        #expect(ex.contains("A board for orchard tasks."))
        #expect(ex.contains("AGENTS.md (first 2500 characters)"))
        #expect(!ex.contains(".env"))
        let d = DetectedRepo(folder: dir.path, isGit: true, excerpts: ex)
        let prompt = projectInterviewPrompt(sheet: ProjectSheet(name: "Orchard", business: "orchard"), detected: [d])
        #expect(prompt.contains("A board for orchard tasks."))
        #expect(prompt.contains("Do not open files or run tools"))
        #expect(!prompt.contains("You may read the folders"))
    }

    @Test("A draft saved before excerpts existed still decodes")
    func oldDraftDecodes() throws {
        let old = #"{"folder": "/x", "baseBranch": "main", "isGit": true, "dirty": false, "stack": [], "ciFiles": [], "hasAgentsFile": false, "hasPrivacyCheck": false, "children": [], "planLimited": false, "baseHasCommits": true}"#
        let d = try JSONDecoder().decode(DetectedRepo.self, from: Data(old.utf8))
        #expect(d.excerpts == nil)
    }
}
