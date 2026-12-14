import Foundation
import Testing
@testable import CherryCore

private func flagValue(_ args: [String], _ flag: String) -> String? {
    guard let index = args.firstIndex(of: flag), index + 1 < args.count else { return nil }
    return args[index + 1]
}

private func flagValues(_ args: [String], _ flag: String) -> [String] {
    var values: [String] = []
    var i = 0
    while i < args.count {
        if args[i] == flag, i + 1 < args.count {
            values.append(args[i + 1])
            i += 2
        } else {
            i += 1
        }
    }
    return values
}

private func extractProbeArguments(from script: String) -> [String]? {
    guard let start = script.range(of: "CLAUDE_ARGS=("),
          let end = script[start.upperBound...].range(of: "\n)")
    else { return nil }
    let body = String(script[start.upperBound..<end.lowerBound])
    return body.matches(of: /"([^"]*)"/).map { String($0.1) }
}

@Suite struct ChatLaunchTests {
    @Test("read-only flags, exact allow list, full deny list, default model")
    func readOnlyArguments() throws {
        let args = chatArguments(
            session: "11111111-2222-3333-4444-555555555555",
            resume: false,
            dirs: ["/tmp/project-repo"],
            prompt: "Why is this card stuck?"
        )

        #expect(args.contains("-p"))
        #expect(flagValue(args, "--output-format") == "json")
        #expect(args.contains("--restricted"))
        #expect(args.contains("--strict-mcp-config"))
        #expect(flagValue(args, "--permission-mode") == "dontAsk")
        #expect(flagValue(args, "--permission-prompts") == "none")
        #expect(flagValue(args, "--tools") == "Read,Grep,Glob,Bash")
        #expect(flagValue(args, "--model") == "claude-sonnet-5-5")

        let allowed = try #require(flagValue(args, "--allowedTools")).split(separator: ",").map(String.init)
        let expectedAllowed = [
            "Read",
            "Grep",
            "Glob",
            "Bash(gh pr view *)",
            "Bash(gh pr diff *)",
            "Bash(gh pr list *)",
        ]
        #expect(allowed == expectedAllowed)
        #expect(allowed.count == 6)
        #expect(!allowed.contains { $0.localizedCaseInsensitiveContains("git") })
        #expect(!allowed.contains("Bash"))

        let disallowed = try #require(flagValue(args, "--disallowedTools")).split(separator: ",").map(String.init)
        let expectedDisallowed = [
            "Edit",
            "Write",
            "NotebookEdit",
            "WebFetch",
            "WebSearch",
            "Task",
            "Bash(git *)",
            "Bash(gh pr * --web*)",
        ]
        for entry in expectedDisallowed {
            #expect(disallowed.contains(entry), "Missing deny entry: \(entry)")
        }
        #expect(disallowed == expectedDisallowed)

        #expect(Array(args.suffix(2)) == ["--", "Why is this card stuck?"])

        let custom = chatArguments(
            session: "11111111-2222-3333-4444-555555555555",
            resume: false,
            model: "claude-haiku-5-5",
            dirs: [],
            prompt: "Hello"
        )
        #expect(flagValue(custom, "--model") == "claude-haiku-5-5")
    }

    @Test("S4 turn 1 uses --session-id, turn 2 uses --resume, one --add-dir per folder")
    func sessionAndDirectories() {
        let folders = ["/vault/garden", "/dev/garden-api", "/dev/garden-web"]
        let turn1 = chatArguments(session: "X", resume: false, dirs: folders, prompt: "First question")
        let turn2 = chatArguments(session: "X", resume: true, dirs: folders, prompt: "Follow-up")

        #expect(flagValue(turn1, "--session-id") == "X")
        #expect(!turn1.contains("--resume"))
        #expect(flagValues(turn1, "--add-dir") == folders)

        #expect(flagValue(turn2, "--resume") == "X")
        #expect(!turn2.contains("--session-id"))
        #expect(flagValues(turn2, "--add-dir") == folders)

        let noDirs = chatArguments(session: "X", resume: false, dirs: [], prompt: "Hi")
        #expect(flagValues(noDirs, "--add-dir").isEmpty)
    }

    @Test("probe script flags equal chatArguments output")
    func probeScriptMatchesChatArguments() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let scriptURL = repoRoot.appendingPathComponent("scripts/chat-readonly-probe.sh")
        let script = try String(contentsOf: scriptURL, encoding: .utf8)
        let probeArgs = try #require(extractProbeArguments(from: script))

        #expect(probeArgs == chatArguments(
            session: "$SESSION_ID",
            resume: false,
            dirs: ["$REPO"],
            prompt: "$PROMPT"
        ))
        #expect(script.contains("\"$CLAUDE\" \"${CLAUDE_ARGS[@]}\""))
        #expect(script.contains("git status --porcelain"))
    }

    @Test("claudeReady gates on version 2.1.53+ and --restricted in --help")
    func versionAndRestrictedGate() {
        let goodHelp = "Usage: claude [options]\n  --restricted   Restricted mode\n  -p, --print\n"
        let missingRestrictedHelp = "Usage: claude [options]\n  -p, --print\n  --restricted-other\n"

        #expect(claudeReady(versionOutput: "2.1.52", helpOutput: goodHelp) != nil)
        #expect(claudeReady(versionOutput: "2.1.52 (Claude Code)\n", helpOutput: goodHelp) != nil)
        #expect(claudeReady(versionOutput: "2.0.99 (Claude Code)", helpOutput: goodHelp) != nil)
        #expect(claudeReady(versionOutput: "1.99.99", helpOutput: goodHelp) != nil)
        #expect(claudeReady(versionOutput: "not a version", helpOutput: goodHelp) != nil)

        #expect(claudeReady(versionOutput: "2.1.53", helpOutput: missingRestrictedHelp) != nil)
        #expect(claudeReady(versionOutput: "2.1.336 (Claude Code)", helpOutput: "") != nil)

        #expect(claudeReady(versionOutput: "2.1.53", helpOutput: goodHelp) == nil)
        #expect(claudeReady(versionOutput: "2.1.53 (Claude Code)\n", helpOutput: "--restricted") == nil)
        #expect(claudeReady(versionOutput: "2.1.336 (Claude Code)", helpOutput: goodHelp) == nil)
        #expect(claudeReady(versionOutput: "2.2.0", helpOutput: goodHelp) == nil)
        #expect(claudeReady(versionOutput: "3.0.0", helpOutput: goodHelp) == nil)
    }

    @Test("findClaude checks ~/.local/bin, /opt/homebrew/bin, /usr/local/bin, then PATH")
    func findClaudeOrder() {
        var probed: [String] = []
        let missing = findClaude(
            home: "/Users/ada/",
            path: "/custom/one:/opt/homebrew/bin::/custom/two/",
            exists: { path in
                probed.append(path)
                return false
            }
        )
        #expect(missing == nil)
        #expect(probed == [
            "/Users/ada/.local/bin/claude",
            "/opt/homebrew/bin/claude",
            "/usr/local/bin/claude",
            "/custom/one/claude",
            "/custom/two/claude",
        ])

        let allSet: Set<String> = [
            "/Users/ada/.local/bin/claude",
            "/opt/homebrew/bin/claude",
            "/usr/local/bin/claude",
            "/custom/one/claude",
        ]
        #expect(findClaude(home: "/Users/ada", path: "/custom/one", exists: { allSet.contains($0) }) == "/Users/ada/.local/bin/claude")

        let noLocal: Set<String> = ["/opt/homebrew/bin/claude", "/usr/local/bin/claude", "/custom/one/claude"]
        #expect(findClaude(home: "/Users/ada", path: "/custom/one", exists: { noLocal.contains($0) }) == "/opt/homebrew/bin/claude")

        let onlyUsrLocalAndPath: Set<String> = ["/usr/local/bin/claude", "/custom/one/claude"]
        #expect(findClaude(home: "/Users/ada", path: "/custom/one", exists: { onlyUsrLocalAndPath.contains($0) }) == "/usr/local/bin/claude")

        let onlyPath: Set<String> = ["/custom/two/claude"]
        #expect(findClaude(home: "/Users/ada", path: "/custom/one:/custom/two", exists: { onlyPath.contains($0) }) == "/custom/two/claude")
    }

    @Test("decodeChatResult reads success and error JSON and rejects invalid payloads")
    func decodeResults() {
        let successJSON = json(#"""
        {
          "type": "result",
          "subtype": "success",
          "is_error": false,
          "session_id": "sess-1111",
          "result": "The card is waiting on a review."
        }
        """#)
        #expect(
            decodeChatResult(successJSON) == ChatResult(
                sessionID: "sess-1111",
                result: "The card is waiting on a review.",
                isError: false
            )
        )

        let errorJSON = json(#"""
        {
          "type": "result",
          "subtype": "error_during_execution",
          "is_error": true,
          "session_id": "sess-2222",
          "result": "Model unavailable"
        }
        """#)
        #expect(
            decodeChatResult(errorJSON) == ChatResult(
                sessionID: "sess-2222",
                result: "Model unavailable",
                isError: true
            )
        )

        let errorsArrayJSON = json(#"""
        {
          "type": "result",
          "subtype": "error_max_turns",
          "is_error": true,
          "session_id": "sess-3333",
          "errors": ["Reached turn limit", "Stopped early"]
        }
        """#)
        #expect(
            decodeChatResult(errorsArrayJSON) == ChatResult(
                sessionID: "sess-3333",
                result: "Reached turn limit\nStopped early",
                isError: true
            )
        )

        #expect(decodeChatResult(json("{}")) == nil)
        #expect(decodeChatResult(json("not json")) == nil)
        #expect(decodeChatResult(json(#"{"type":"system","session_id":"s","result":"x"}"#)) == nil)
        #expect(decodeChatResult(json(#"{"session_id":"","result":"x","is_error":false}"#)) == nil)
        #expect(decodeChatResult(json(#"{"session_id":"s"}"#)) == nil)
    }
}
