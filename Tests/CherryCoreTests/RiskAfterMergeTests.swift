import Foundation
import Testing
@testable import CherryCore

// CF-327: after an auto-merge the PR comment says "Merged at <sha7>" and the log gets a `merged` line; a revert of an
// auto-merged PR pauses auto-merge for its repo. Invented repos and PRs; every gh call is a fake.

private let prURL = "https://github.com/acme/garden-api/pull/7"
private let repoName = "acme/garden-api"
private let head = "abc1234def5678abc1234def5678abc1234def56"
private let mergeSha = "9f8e7d6c5b4a39f8e7d6c5b4a39f8e7d6c5b4a3"

/// Answers gh by its first words and keeps every call and every comment write.
private final class FakeGh: CommandRunner, @unchecked Sendable {
    var commands: [[String]] = []
    var bodies: [(method: String, body: String)] = []
    var savedComment = ""
    var merged = "[]"

    func run(_ args: [String], in dir: URL) -> CommandResult {
        commands.append(args)
        func ok(_ s: String) -> CommandResult { CommandResult(status: 0, out: s, err: "") }
        if args.starts(with: ["gh", "pr", "list"]) { return ok(merged) }
        if args.starts(with: ["gh", "api", "user"]) { return ok("garden-bot\n") }
        if args.starts(with: ["gh", "api", "--include"]) {
            let method = args.contains("POST") ? "POST" : "PATCH"
            if let field = args.first(where: { $0.hasPrefix("body=@") }) {
                bodies.append((method, (try? String(contentsOfFile: String(field.dropFirst(6)), encoding: .utf8)) ?? ""))
            }
            return ok("HTTP/2.0 200 OK\n\n{\"id\":11}")
        }
        if args.starts(with: ["gh", "api"]), args.contains(where: { $0.hasSuffix("/issues/comments/11") }) {
            let data = try! JSONSerialization.data(withJSONObject: ["id": 11, "body": savedComment])
            return ok(String(data: data, encoding: .utf8)!)
        }
        if args.starts(with: ["gh", "api"]), args.contains(where: { $0.hasSuffix("/comments") }) { return ok("[[]]") }
        return CommandResult(status: 1, out: "", err: "unexpected \(args)")
    }

    func count(_ prefix: [String]) -> Int { commands.filter { $0.starts(with: prefix) }.count }
    var commentCalls: Int { commands.filter { $0.contains { $0.contains("comments") } }.count }
}

/// A dispatcher folder with a risk log, a saved comment and an overrides file.
private struct Setup {
    let dir: URL
    let overrides: URL

    init(riskComment: Bool? = nil) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cf327-\(UUID().uuidString)")
        dir = root.appendingPathComponent("dispatcher")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var o = DispatcherOverrides()
        var r = RepoOverride()
        r.riskComment = riskComment
        o.repos[repoName] = r
        overrides = root.appendingPathComponent("dispatcher-overrides.json")
        try JSONEncoder().encode(o).write(to: overrides)
    }

    var logURL: URL { dir.appendingPathComponent("risk-log.jsonl") }
    var stateURL: URL { dir.appendingPathComponent("risk-state.json") }
    func log() -> [RiskLogLine] { readRiskLog(logURL) }
    func state() -> RiskState { readRiskState(stateURL) }

    func seedComment(_ body: String) throws {
        let state = RiskState(comments: [prURL: RiskComment(id: 11, bodyHash: riskBodyHash(body), head: head)])
        try writeRiskStateAtomically(state, to: stateURL)
    }

    func seedLine(repo: String = repoName, pr: Int = 7, card: String = "CF-900", decision: RiskDecision,
                  at: Date = ago(60), mergeSha: String? = nil) throws {
        let line = RiskLogLine(at: at, card: card, repo: repo, pr: pr, title: "Water the garden", head: head, base: "main",
                               kinds: [.runtime], hardBlocks: [], rule: RiskLogRating(radius: .small, door: .twoWay),
                               judge: RiskLogJudge(status: "ok", radius: .small, door: .twoWay),
                               final: RiskLogRating(radius: .small, door: .twoWay), reviewEffort: DiffEffort(nonTestLines: 1, files: 1),
                               mergeReaches: .prod, checks: RiskLogChecks(count: 1, state: "green"), decision: decision,
                               reasons: [], mergeSha: mergeSha)
        try appendRiskLog(line, to: logURL)
    }
}

/// The comment as riskRefresh last wrote it: eligible, nothing missing.
private func eligibleBody() -> String {
    let rating = RiskRating(radius: Rated(.small, why: ["one runtime file"]), door: Rated(.twoWay, why: ["no destructive change"]))
    let ev = RiskEvaluation(repo: repoName, pr: 7, head: head, base: "main", signals: RiskSignals(kinds: ["src/garden/water.swift": .runtime]),
                            importers: ImporterCount(direct: 0, total: 0, method: .graph), rule: rating, judge: .pending,
                            final: rating, mergeReaches: .prod, autoMerge: .eligible(missing: []))
    return renderRiskComment(ev, lang: .en, ratedAt: ago(60))
}

private func merged(_ s: Setup, _ gh: FakeGh) async -> RiskOutput {
    await riskMerged(dir: s.dir.path, card: "CF-900", prURL: prURL, head: head, mergeSha: mergeSha, runner: gh, clock: { noon },
                     overridesPath: s.overrides.path)
}

private func revertList(_ revertPr: Int = 12) -> String {
    let data = try! JSONSerialization.data(withJSONObject: [
        ["number": revertPr, "title": "Revert \"Water the garden\"", "body": "This reverts commit \(mergeSha.prefix(10)).",
         "mergedAt": "2026-12-08T11:30:00Z"],
        ["number": 9, "title": "Prune the hedge", "body": "Trims it.", "mergedAt": "2026-12-08T11:00:00Z"],
    ])
    return String(data: data, encoding: .utf8)!
}

@Suite struct RiskAfterMergeTests {
    @Test("merged edits the row and logs merged") func mergedEditsRow() async throws {
        let s = try Setup()
        let body = eligibleBody()
        try s.seedComment(body)
        try s.seedLine(decision: .eligibleWaiting)
        let gh = FakeGh()
        gh.savedComment = body

        let out = await merged(s, gh)

        #expect(gh.bodies.map(\.method) == ["PATCH"])
        #expect(gh.bodies.first?.body.contains("Merged at \(mergeSha.prefix(7))") == true)
        #expect(gh.count(["gh", "pr", "merge"]) == 0)
        #expect(out.decision == .merged)
        #expect(out.comment == .edited)
        let last = try #require(s.log().last)
        #expect(last.decision == .merged)
        #expect(last.head == head)
        #expect(last.mergeSha == mergeSha)
        let raw = try String(contentsOf: s.logURL, encoding: .utf8).split(separator: "\n").last.map(String.init) ?? ""
        #expect(raw.contains(#""decision":"merged""#))
    }

    @Test("merged with comment off still logs") func mergedCommentOff() async throws {
        let s = try Setup(riskComment: false)
        let body = eligibleBody()
        try s.seedComment(body)
        try s.seedLine(decision: .eligibleWaiting)
        let gh = FakeGh()
        gh.savedComment = body

        let out = await merged(s, gh)

        #expect(gh.commentCalls == 0)
        #expect(gh.bodies.isEmpty)
        #expect(out.comment == .off)
        let last = try #require(s.log().last)
        #expect(last.decision == .merged)
        #expect(last.mergeSha == mergeSha)
    }

    @Test("revert scan pauses the repo") func revertPauses() async throws {
        let s = try Setup()
        try s.seedLine(decision: .merged, mergeSha: mergeSha)
        let gh = FakeGh()
        gh.merged = revertList()

        let notices = await riskScanReverts(dir: s.dir.path, runner: gh, clock: { noon })

        #expect(gh.count(["gh", "pr", "list", "--repo", repoName, "--state", "merged", "--limit", "30",
                          "--json", "number,title,body,mergedAt"]) == 1)
        let text = "Auto-merge for \(repoName) is paused: #12 reverted #7. Resume it in Cherry Flow ▸ Settings."
        #expect(notices == [RevertNotice(repo: repoName, card: "CF-900", pr: 7, revertPr: 12, text: text)])
        let pause = try #require(s.state().pauses[repoName])
        #expect(pause.revertPr == 12)
        #expect(pause.pr == 7)
        #expect(pause.at == noon)
        #expect(pauseActive(pause, resumedAt: nil))
        let last = try #require(s.log().last)
        #expect(last.decision == .paused)
        #expect(last.pr == 7)
    }

    @Test("same revert is reported once") func revertOnce() async throws {
        let s = try Setup()
        try s.seedLine(decision: .merged, mergeSha: mergeSha)
        let gh = FakeGh()
        gh.merged = revertList()

        let first = await riskScanReverts(dir: s.dir.path, runner: gh, clock: { noon })
        #expect(first.count == 1)
        let lines = s.log().count
        let state = s.state()

        let second = await riskScanReverts(dir: s.dir.path, runner: gh, clock: { noon.addingTimeInterval(1800) })
        #expect(second.isEmpty)
        #expect(s.log().count == lines)
        #expect(s.state() == state)
    }

    @Test("quiet repos are not listed") func quietRepos() async throws {
        let s = try Setup()
        // Merged 31 days ago, and a repo that was only evaluated.
        try s.seedLine(decision: .merged, at: ago(31 * 24 * 60), mergeSha: mergeSha)
        try s.seedLine(repo: "acme/tool-shed", pr: 3, decision: .eligibleWaiting, at: ago(10))
        let gh = FakeGh()
        gh.merged = revertList()

        let notices = await riskScanReverts(dir: s.dir.path, runner: gh, clock: { noon })

        #expect(notices.isEmpty)
        #expect(gh.count(["gh", "pr", "list"]) == 0)
        #expect(s.state().pauses.isEmpty)
    }

    @Test("CF-327 the after-merge English text is listed as machine-read") func machineRead() throws {
        let found = untranslatedSentences(in: try sourceLines("Sources/CherryCore/RiskAfterMerge.swift"), allow: "RiskAfterMerge")
        #expect(found == [], "\(found.joined(separator: "\n"))")
        let file = packageRoot.appendingPathComponent("Tests/CherryCoreTests/Fixtures/machine-read/RiskAfterMerge.txt")
        #expect(parseMachineRead(try String(contentsOf: file, encoding: .utf8)).missingReason == [])
    }
}
