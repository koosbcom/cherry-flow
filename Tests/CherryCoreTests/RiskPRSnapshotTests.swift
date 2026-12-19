import Foundation
import Testing
@testable import CherryCore

// Invented repo and PR. The fake answers each gh call by its first words and records every call;
// waits go to a recorder, so no test sleeps.

private let prURL = "https://github.com/acme/garden-api/pull/7"
private let head = "abc1234def5678"

private final class FakeGh: CommandRunner, @unchecked Sendable {
    var commands: [[String]] = []
    /// One answer per `gh pr view`, in order; the last one repeats.
    var views: [String]
    var files = (1...3).map { "src/f\($0).swift" }.joined(separator: "\n") + "\n"
    var diff = "diff --git a/src/f1.swift b/src/f1.swift\n+let x = 1\n"
    var checks = CommandResult(status: 0, out: #"[{"name":"build","bucket":"pass"},{"name":"lint","bucket":"pending"}]"#, err: "")
    var required = CommandResult(status: 0, out: #"[{"name":"build"}]"#, err: "")
    var behind = "4\n"
    var failOn: [String]?

    init(views: [String] = ["MERGEABLE"]) { self.views = views }

    func view(_ mergeable: String) -> String {
        #"{"number":7,"title":"Add watering","headRefOid":"\#(head)","baseRefName":"main","isDraft":false,"state":"OPEN","mergeable":"\#(mergeable)"}"#
    }

    func run(_ args: [String], in dir: URL) -> CommandResult {
        commands.append(args)
        if let failOn, args.starts(with: failOn) { return CommandResult(status: 1, out: "", err: "HTTP 502: bad gateway") }
        func ok(_ s: String) -> CommandResult { CommandResult(status: 0, out: s, err: "") }
        switch Array(args.prefix(3)) {
        case ["gh", "pr", "view"]:
            let n = commands.filter { $0.starts(with: ["gh", "pr", "view"]) }.count
            return ok(view(views[min(n, views.count) - 1]))
        case ["gh", "pr", "diff"]: return ok(diff)
        case ["gh", "pr", "checks"]: return args.contains("--required") ? required : checks
        default: break
        }
        if args.starts(with: ["gh", "api"]) {
            if args.contains(where: { $0.hasSuffix("/files") }) { return ok(files) }
            if args.contains(where: { $0.contains("/compare/") }) { return ok(behind) }
        }
        return CommandResult(status: 1, out: "", err: "unexpected \(args)")
    }

    func calls(_ prefix: [String]) -> [[String]] { commands.filter { $0.starts(with: prefix) } }
}

private actor Waits {
    var seconds: [Double] = []
    func add(_ s: Double) { seconds.append(s) }
}

private func read(_ gh: FakeGh, _ waits: Waits = Waits(), url: String = prURL) async throws -> PRSnapshot {
    try await readPRSnapshot(prURL: url, runner: gh, sleep: { await waits.add($0) })
}

@Suite struct RiskPRSnapshotTests {
    @Test("files come from the paginated files API") func filesFromAPI() async throws {
        let gh = FakeGh()
        // gh --paginate joins both pages (100 + 20) into one output.
        gh.files = (1...120).map { "src/file\($0).swift" }.joined(separator: "\n") + "\n"
        let s = try await read(gh)
        #expect(s.files.count == 120)
        #expect(s.files.first == "src/file1.swift" && s.files.last == "src/file120.swift")
        let call = try #require(gh.calls(["gh", "api"]).first { $0.contains("repos/acme/garden-api/pulls/7/files") })
        #expect(call.contains("--paginate"))
        #expect(call.contains(".[].filename"))
        #expect(s.repo == "acme/garden-api" && s.number == 7 && s.title == "Add watering")
        #expect(s.head == head && s.base == "main" && s.isDraft == false && s.state == "OPEN")
        #expect(s.mergeable == true)
        #expect(s.diff.contains("+let x = 1"))
        #expect(s.checks == [PRCheck(name: "build", bucket: .pass), PRCheck(name: "lint", bucket: .pending)])
        #expect(s.required == ["build"])
    }

    @Test("unknown mergeable is read three times") func unknownMergeable() async throws {
        let gh = FakeGh(views: ["UNKNOWN", "UNKNOWN", "UNKNOWN"])
        let waits = Waits()
        let s = try await read(gh, waits)
        #expect(gh.calls(["gh", "pr", "view"]).count == 3)
        #expect(await waits.seconds == [2, 2])
        #expect(s.mergeable == nil)

        let gh2 = FakeGh(views: ["UNKNOWN", "MERGEABLE"])
        let waits2 = Waits()
        let s2 = try await read(gh2, waits2)
        #expect(gh2.calls(["gh", "pr", "view"]).count == 2)
        #expect(await waits2.seconds == [2])
        #expect(s2.mergeable == true)

        let gh3 = FakeGh(views: ["CONFLICTING"])
        let waits3 = Waits()
        #expect(try await read(gh3, waits3).mergeable == false)
        #expect(await waits3.seconds.isEmpty)
        let view = try #require(gh3.calls(["gh", "pr", "view"]).first)
        #expect(view == ["gh", "pr", "view", prURL, "--json", "number,title,headRefOid,baseRefName,isDraft,state,mergeable"])
    }

    @Test("no checks is an empty list") func noChecks() async throws {
        let gh = FakeGh()
        gh.checks = CommandResult(status: 1, out: "", err: "no checks reported on the 'feature/water' branch\n")
        gh.required = CommandResult(status: 0, out: #"[{"name":"ci / test"}]"#, err: "")
        let s = try await read(gh)
        #expect(s.checks.isEmpty)
        #expect(s.required == ["ci / test"])
        #expect(gh.calls(["gh", "pr", "checks"]).contains(["gh", "pr", "checks", prURL, "--json", "name,bucket"]))
        #expect(gh.calls(["gh", "pr", "checks"]).contains(["gh", "pr", "checks", prURL, "--required", "--json", "name"]))

        let none = FakeGh()
        none.checks = CommandResult(status: 1, out: "", err: "no checks reported on the 'feature/water' branch")
        none.required = CommandResult(status: 1, out: "", err: "no required checks reported on the 'feature/water' branch")
        let s2 = try await read(none)
        #expect(s2.checks.isEmpty && s2.required.isEmpty)
    }

    @Test("behind_by is read from compare") func behindBy() async throws {
        let gh = FakeGh()
        gh.behind = "4\n"
        let s = try await read(gh)
        #expect(s.behindBy == 4)
        #expect(gh.calls(["gh", "api"]).contains(["gh", "api", "repos/acme/garden-api/compare/main...\(head)", "--jq", ".behind_by"]))

        let failing = FakeGh()
        failing.failOn = ["gh", "pr", "diff"]
        do {
            _ = try await read(failing)
            Issue.record("a failing gh call must throw")
        } catch let e as RiskPRSnapshotError {
            guard case .gh(let command, _, let message) = e else { Issue.record("wrong error \(e)"); return }
            #expect(command == ["gh", "pr", "diff", prURL])
            #expect(message.contains("bad gateway"))
        }
    }

    @Test("bad URL makes no gh call") func badURL() async throws {
        for url in ["https://github.com/acme/garden-api/issues/7", "https://gitlab.com/acme/garden-api/pull/7",
                    "https://github.com/acme/pull/7", "https://github.com/acme/garden-api/pull/x", "not a url"] {
            let gh = FakeGh()
            await #expect(throws: RiskPRSnapshotError.self) { try await read(gh, url: url) }
            #expect(gh.commands.isEmpty)
            #expect(throws: RiskPRSnapshotError.self) { try prRepoAndNumber(url) }
        }
        let parsed = try prRepoAndNumber(prURL)
        #expect(parsed.repo == "acme/garden-api" && parsed.number == 7)
    }

    @Test("request and output round-trip") func roundTrip() throws {
        let request = RiskRequest(mode: .gate, dir: "/tmp/dispatcher", overridesPath: "/tmp/overrides.json", card: "CF-1",
                                  prURL: prURL, kind: .task, worktree: "/w/garden-api-CF-1", verifiedHead: head, allowed: true,
                                  judge: ResolvedPick(provider: "claudeAgent", model: "claude-sonnet-5-5"),
                                  fallback: ResolvedPick(provider: "codex", model: "gpt-6.2-sol", effort: "high"))
        let back = try riskJSONDecoder().decode(RiskRequest.self, from: riskJSONEncoder().encode(request))
        #expect(back == request)
        let bare = RiskRequest(mode: .refresh, dir: "/d", overridesPath: "/o.json", card: "CF-2", prURL: prURL, kind: .single)
        #expect(try riskJSONDecoder().decode(RiskRequest.self, from: riskJSONEncoder().encode(bare)) == bare)
        let requestJSON = try #require(String(data: riskJSONEncoder().encode(request), encoding: .utf8))
        for key in ["\"mode\":\"gate\"", "\"dir\"", "\"overridesPath\"", "\"card\"", "\"prURL\"", "\"kind\":\"task\"",
                    "\"worktree\"", "\"verifiedHead\"", "\"allowed\":true", "\"judge\"", "\"fallback\""] {
            #expect(requestJSON.contains(key), "missing \(key)")
        }

        let output = RiskOutput(decision: .eligibleWaiting, eligible: true, action: .updatedBranch, head: head,
                                reasons: ["behind base by 4"], cardText: "Eligible, waiting", checks: 3, comment: .retryLater)
        let data = try riskJSONEncoder().encode(output)
        #expect(try riskJSONDecoder().decode(RiskOutput.self, from: data) == output)
        let json = try #require(String(data: data, encoding: .utf8))
        #expect(json.contains(#""action":"updatedBranch""#))
        #expect(json.contains(#""comment":"retryLater""#))
        #expect(json.contains(#""decision":"eligible-waiting""#))
        for key in ["\"eligible\":true", "\"head\"", "\"reasons\"", "\"cardText\"", "\"checks\":3"] {
            #expect(json.contains(key), "missing \(key)")
        }
        #expect(RiskOutput.Action.allCases.map(\.rawValue) == ["none", "merge", "updatedBranch"])
        #expect(RiskOutput.Comment.allCases.map(\.rawValue) == ["posted", "edited", "unchanged", "off", "retryLater", "failed"])
    }
}
