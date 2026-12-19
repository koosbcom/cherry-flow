import Foundation
import Testing
@testable import CherryCore

// CF-329: the cherry-risk command line. Each command with its arguments becomes the right RiskCommand;
// a wrong argument is a usage error. Invented folders, cards and PRs.

private let pr = "https://github.com/acme/garden-api/pull/7"

@Suite struct RiskCommandLineTests {
    @Test("refresh and gate arguments parse")
    func refreshAndGate() throws {
        let short = try parseRiskCommand(["refresh", "--dir", "/tmp/d", "--card", "CF-900", "--pr", pr, "--kind", "task"]).get()
        #expect(short == .evaluate(RiskRequest(mode: .refresh, dir: "/tmp/d", overridesPath: riskDefaultOverridesPath,
                                               card: "CF-900", prURL: pr, kind: .task)))

        let full = try parseRiskCommand([
            "gate", "--dir", "/tmp/d", "--card", "CF-901", "--pr", pr, "--kind", "feature",
            "--worktree", "/tmp/wt", "--verified-head", "abc123", "--allowed", "false",
            "--judge", "claude:claude-opus-5-5:high", "--fallback-judge", "codex:gpt-6",
            "--overrides", "/tmp/o.json",
        ]).get()
        #expect(full == .evaluate(RiskRequest(
            mode: .gate, dir: "/tmp/d", overridesPath: "/tmp/o.json", card: "CF-901", prURL: pr, kind: .featureBranch,
            worktree: "/tmp/wt", verifiedHead: "abc123", allowed: false,
            judge: ResolvedPick(provider: "claude", model: "claude-opus-5-5", effort: "high"),
            fallback: ResolvedPick(provider: "codex", model: "gpt-6"))))

        for (word, kind) in [("stage", RiskPRKind.stage), ("promote", .promote), ("single", .single)] {
            let r = try parseRiskCommand(["refresh", "--dir", "d", "--card", "c", "--pr", pr, "--kind", word,
                                          "--allowed", "true"]).get()
            guard case .evaluate(let req) = r else { Issue.record("not evaluate"); continue }
            #expect(req.kind == kind)
            #expect(req.allowed == true)
        }
    }

    @Test("merged arguments parse")
    func merged() throws {
        let r = try parseRiskCommand(["merged", "--dir", "/tmp/d", "--card", "CF-900", "--pr", pr,
                                      "--head", "abc123", "--merge-sha", "9f8e7d"]).get()
        #expect(r == .merged(dir: "/tmp/d", card: "CF-900", prURL: pr, head: "abc123", mergeSha: "9f8e7d"))
        #expect(throws: RiskUsageError.self) {
            try parseRiskCommand(["merged", "--dir", "/tmp/d", "--card", "CF-900", "--pr", pr, "--head", "abc123"]).get()
        }
    }

    @Test("scan-reverts arguments parse")
    func scanReverts() throws {
        #expect(try parseRiskCommand(["scan-reverts", "--dir", "/tmp/d"]).get() == .scanReverts(dir: "/tmp/d"))
        #expect(throws: RiskUsageError.self) { try parseRiskCommand(["scan-reverts"]).get() }
    }

    @Test("bad kind and missing pr are usage errors")
    func usageErrors() {
        #expect(throws: RiskUsageError.self) {
            try parseRiskCommand(["refresh", "--dir", "d", "--card", "c", "--pr", pr, "--kind", "hotfix"]).get()
        }
        #expect(throws: RiskUsageError.self) {
            try parseRiskCommand(["refresh", "--dir", "d", "--card", "c", "--kind", "task"]).get()
        }
        #expect(throws: RiskUsageError.self) { try parseRiskCommand(["refresh"]).get() }
        #expect(throws: RiskUsageError.self) { try parseRiskCommand([]).get() }
        #expect(throws: RiskUsageError.self) { try parseRiskCommand(["launch"]).get() }
        #expect(throws: RiskUsageError.self) {
            try parseRiskCommand(["refresh", "--dir", "d", "--card", "c", "--pr", pr, "--kind", "task", "--allowed", "maybe"]).get()
        }
        #expect(throws: RiskUsageError.self) {
            try parseRiskCommand(["refresh", "--dir", "d", "--card", "c", "--pr", pr, "--kind", "task", "--judge", "claude"]).get()
        }
        #expect(throws: RiskUsageError.self) {
            try parseRiskCommand(["refresh", "--dir", "d", "--card", "c", "--pr", pr, "--kind", "task", "--dir"]).get()
        }
    }
}
