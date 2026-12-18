import Foundation
import Testing
@testable import CherryCore

// The shared catalog for explaining decisions. Every sample is invented.

@Suite struct ExplainBlocksTests {
    private func parse(_ json: String) -> (blocks: [ExplainBlock], problems: [String]) {
        explainBlocks(from: try? JSONSerialization.jsonObject(with: Data(json.utf8)))
    }

    @Test("R91 every block type in the catalog decodes") func all() {
        let r = parse(#"""
        [{"type":"verdict","tone":"warn","text":"The repo has no required check."},
         {"type":"note","text":"So the dispatcher waits for nothing."},
         {"type":"compare","options":[{"name":"Check again","leadsTo":"Same question in 60 minutes","bad":["no progress"]},{"name":"Open the PR","leadsTo":"You update the branch","recommended":true}]},
         {"type":"steps","steps":[{"text":"Builder pushed","state":"done"},{"text":"Checks","state":"blocked"}]},
         {"type":"checklist","items":[{"text":"Tests pass","state":"pass"},{"text":"Lint","state":"unknown"}]},
         {"type":"diff","file":"src/a.ts","lines":[{"kind":"remove","text":"old()"},{"kind":"add","text":"new()"}]},
         {"type":"fact","label":"Required checks","value":"none","source":"branch protection on main"},
         {"type":"sources","checked":["the PR's checks tab"],"assumed":["CI config is unchanged"]}]
        """#)
        #expect(r.problems == ["use at most 6 blocks, not 8"])
        #expect(r.blocks.count == 6)
        #expect(r.blocks.first == .verdict(.warn, "The repo has no required check."))
    }

    @Test("R91 a bad block is dropped and named; the good ones stay") func badBlocks() {
        let r = parse(#"[{"type":"chart","data":[1,2]},{"type":"verdict","tone":"great","text":"x"},{"type":"note","text":"Kept."},{"type":"steps","steps":[{"text":"a","state":"soon"}]}]"#)
        #expect(r.blocks == [.note("Kept.")])
        #expect(r.problems.count == 3)
        #expect(r.problems.contains { $0.contains("chart") })
        #expect(parse(#"{"type":"note"}"#).problems == ["\"blocks\" must be a list of block objects"])
    }

    @Test("R91 long texts are cut and named; lists are capped") func limits() {
        let long = String(repeating: "a", count: 400)
        let r = parse(#"[{"type":"note","text":"\#(long)"}]"#)
        #expect(r.blocks == [.note(String(repeating: "a", count: ExplainLimits.text))])
        #expect(r.problems.count == 1)
        let items = (1...10).map { #"{"text":"i\#($0)","state":"pass"}"# }.joined(separator: ",")
        if case .checklist(let c) = parse(#"[{"type":"checklist","items":[\#(items)]}]"#).blocks.first { #expect(c.count == ExplainLimits.items) } else { Issue.record("no checklist") }
    }

    @Test("R92 the worst tells are found, plain text passes") func slop() {
        #expect(slopProblems("The repo has no required check, so the dispatcher waited 60 minutes.").isEmpty)
        #expect(slopProblems("It's crucial to note the pipeline\u{2014}which is robust\u{2014}failed.").count >= 3)
        #expect(!slopProblems("**Status:** red").isEmpty)
        #expect(!parse(#"[{"type":"note","text":"We should leverage the cache."}]"#).problems.isEmpty)
        let rules = plainWritingRules.components(separatedBy: "Example, bad").first ?? ""
        #expect(rules.contains("Sergio") && !rules.contains("\u{2014}")) // the dash appears only in the bad example
        #expect(explainCatalog.contains("\"type\":\"verdict\""))
    }

    @Test("CF-396 a commands block decodes whole; one with no commands is refused") func commands() {
        let r = parse(#"""
        [{"type":"commands","commands":[{"label":"Run the tests","command":"swift test --filter StuckTests"},
                                        {"label":"Open the PR","command":"gh pr view 12 --repo acme/storefront --web"}]}]
        """#)
        #expect(r.problems.isEmpty)
        #expect(r.blocks == [.commands([CopyCommand("Run the tests", "swift test --filter StuckTests"),
                                        CopyCommand("Open the PR", "gh pr view 12 --repo acme/storefront --web")])])
        #expect(r.blocks.first?.texts == ["Run the tests", "Open the PR"]) // commands are code, not checked as prose
        for empty in [#"[{"type":"commands","commands":[]}]"#, #"[{"type":"commands"}]"#] {
            let e = parse(empty)
            #expect(e.blocks.isEmpty)
            #expect(e.problems.contains { $0.contains("commands") && $0.contains("non-empty") })
        }
        let noCommand = parse(#"[{"type":"commands","commands":[{"label":"Run it"}]}]"#)
        #expect(noCommand.blocks.isEmpty && noCommand.problems.contains { $0.contains("\"label\" and \"command\"") })
        #expect(explainCatalog.contains("\"type\":\"commands\""))
    }

    @Test("CF-396 Copy all puts every command on the clipboard, one per line") func copyAll() {
        let c = [CopyCommand("Build", "swift build"), CopyCommand("Test", "swift test"), CopyCommand("Deploy", "cherry-flow run --card CF-12 -- npm run deploy")]
        #expect(copyAllText(c) == "swift build\nswift test\ncherry-flow run --card CF-12 -- npm run deploy")
        #expect(copyAllText(c).split(separator: "\n").map(String.init) == c.map(\.command))
    }

    @Test("CF-396 a command is shown and copied exactly as written; only a multi-line one is refused") func commandShape() {
        let long = "swift test --filter " + String(repeating: "Suite", count: 300)
        let r = parse(#"[{"type":"commands","commands":[{"label":"Long","command":"\#(long)"},{"label":"Two","command":"cd app\nswift test"},{"label":"Space","command":"touch my\\ "}]}]"#)
        #expect(r.blocks == [.commands([CopyCommand("Long", long), CopyCommand("Space", #"touch my\ "#)])])
        #expect(r.problems.count == 1 && r.problems[0].contains("one line"))
        #expect(parse(#"[{"type":"commands","commands":[{"label":"Blank","command":"   "}]}]"#).blocks.isEmpty)
    }

    private let wrapper = #""$HOME/Library/Application Support/Cherry Flow/bin/cherry-flow" run --card CF-12 -- "#

    @Test("CF-396 a command with a credential shows whole through the installed CLI path, never with the secret's value") func credentialCommand() {
        let wrapped = wrapper + #"sh -c 'printf "Authorization: Bearer %s" "$DEPLOY_KEY" | curl -H @- https://api.example.test/deploy'"#
        let json = try! JSONSerialization.data(withJSONObject: [["type": "commands", "commands": [["label": "Deploy with the key", "command": wrapped]]]])
        let r = explainBlocks(from: try? JSONSerialization.jsonObject(with: json), credentials: ["DEPLOY_KEY"])
        #expect(r.problems.isEmpty)
        #expect(r.blocks == [.commands([CopyCommand("Deploy with the key", wrapped)])])
        #expect(wrapped.hasPrefix(credentialRunPrefix) && credentialRunRule.contains(credentialRunPrefix.trimmingCharacters(in: .whitespaces)))
        #expect(explainCatalog.contains(credentialRunPrefix))
        // Pointers at a secret and counts are not secrets.
        for fine in ["GH_TOKEN_FILE=~/.config/token gh auth status", "swift test --filter TokenTests", "llm --max-tokens 128 'hi'", "MAX_TOKENS=256 ./run.sh",
                     #"curl -H "Authorization: Bearer $TOKEN" https://x.test"#] {
            #expect(commandProblem(fine) == nil, "\(fine)")
        }
    }

    @Test("CF-396 a secret written inline is refused and dropped") func inlineSecrets() {
        for leak in ["API_TOKEN=sk-live-123 npm run deploy", "curl --password hunter2 https://x.test", "STRIPE_SECRET_KEY='abc' node pay.js", "deploy --api-key=abc123",
                     #"curl -H "Authorization: Bearer sk-live-123" https://api.example.test"#, "curl -u ana:hunter2 https://x.test", "git clone https://ana:hunter2@git.example.test/r.git"] {
            let p = commandProblem(leak)
            #expect(p?.contains(credentialRunPrefix) == true, "\(leak)")
            let json = try! JSONSerialization.data(withJSONObject: [["type": "commands", "commands": [["label": "Leak", "command": leak]]]])
            let b = explainBlocks(from: try? JSONSerialization.jsonObject(with: json))
            #expect(b.blocks.isEmpty && b.problems.count == 1, "\(leak)")
        }
    }

    @Test("CF-396 a declared credential is read only inside the wrapper, where the wrapped command expands it") func declaredCredential() {
        let names: Set<String> = ["DEPLOY_KEY"]
        // No wrapper, or the bare name that a default PATH can't find.
        #expect(commandProblem(#"curl -H "Authorization: Bearer $DEPLOY_KEY" https://x.test"#, credentials: names)?.contains("without the wrapper") == true)
        #expect(commandProblem(#"cherry-flow run --card CF-12 -- sh -c 'echo "$DEPLOY_KEY"'"#, credentials: names)?.contains("without the wrapper") == true)
        // Wrapped, but the user's shell would expand it before the wrapper runs.
        #expect(commandProblem(wrapper + #"curl -H "Authorization: Bearer ${DEPLOY_KEY}" https://x.test"#, credentials: names)?.contains("expand DEPLOY_KEY") == true)
        #expect(commandProblem(wrapper + #"sh -c 'curl -K - <<< "$DEPLOY_KEY_FILE"'"#, credentials: names) == nil) // another name
        #expect(commandProblem(wrapper + #"sh -c 'printf "%s" "$DEPLOY_KEY" | ./use-key'"#, credentials: names) == nil)
        #expect(commandProblem(#"echo "$DEPLOY_KEY""#) == nil) // not declared: nothing to check
    }

    @Test("CF-396 F7 a declared credential is expanded by a shell the wrapper starts, never passed to a program as text") func childShellExpands() {
        let names: Set<String> = ["DEPLOY_KEY"]
        // The wrapper runs curl with no shell: curl would get the six letters $DEPLOY_KEY.
        // (Refused by the header check too, since the `$` sits in single quotes.)
        #expect(commandProblem(wrapper + #"curl -H 'Authorization: Bearer $DEPLOY_KEY' https://x.test"#, credentials: names) != nil)
        #expect(commandProblem(wrapper + #"curl --data-urlencode key=$DEPLOY_KEY https://x.test"#, credentials: names)?.contains("expand") == true)
        // Inside sh -c but single-quoted again in the script: the child shell does not expand it either.
        #expect(commandProblem(wrapper + #"sh -c 'echo '\''$DEPLOY_KEY'\'''"#, credentials: names)?.contains("plain text") == true)
        for ok in [#"sh -c 'printf "%s" "$DEPLOY_KEY" | ./use-key'"#, #"/bin/bash -c './deploy --key "$DEPLOY_KEY"'"#,
                   #"sh -c 'curl -u "ci:$DEPLOY_KEY" https://x.test'"#, #"sh -c 'curl -H "Authorization: Bearer $DEPLOY_KEY" https://x.test'"#,
                   #"sh -c 'git clone https://ci:$DEPLOY_KEY@git.example.test/r.git'"#, #"zsh -c './deploy "${DEPLOY_KEY}"'"#] {
            #expect(commandProblem(wrapper + ok, credentials: names) == nil, "\(ok)")
        }
        #expect(firstShellWord(#"'a b'"c d"\ e f"#) == "a bc d e")
    }

    @Test("CF-396 F6 strict: API_TOKEN=%s is refused; a printf format passes only in an Authorization header of a printf command") func formatOnlyInPrintfHeader() {
        #expect(commandProblem("API_TOKEN=%s ./fmt.sh") != nil)
        #expect(commandProblem("deploy --api-key %s") != nil)
        #expect(commandProblem(#"curl -H "Authorization: Bearer %s" https://x.test"#) != nil) // no printf fills it
        let s6 = credentialRunPrefix + #"CF-4 -- sh -c 'printf "Authorization: Bearer %s" "$BILLING_SANDBOX_KEY" | curl -H @- https://sandbox.example.test/webhook'"#
        #expect(commandProblem(s6, credentials: ["BILLING_SANDBOX_KEY"]) == nil)
    }

    @Test("CF-396 F10 inside the wrapper the child script's own quotes decide; a value it single-quotes is still refused") func childScriptQuotes() {
        let names: Set<String> = ["DEPLOY_KEY"]
        #expect(commandProblem(wrapper + #"sh -c 'curl -u "ci:$DEPLOY_KEY" https://x.test'"#, credentials: names) == nil)
        #expect(commandProblem(wrapper + #"sh -c 'curl -H "Authorization: Bearer "$DEPLOY_KEY"" https://x.test'"#, credentials: names) == nil)
        #expect(commandProblem(wrapper + #"sh -c 'git clone https://ci:$DEPLOY_KEY@git.example.test/r.git'"#, credentials: names) == nil)
        #expect(commandProblem(wrapper + #"sh -c 'curl -u '\''ci:$DEPLOY_KEY'\'' https://x.test'"#, credentials: names) != nil)
        // Anything after the -c word: read as typed, so the outer single quotes still count.
        #expect(commandProblem(wrapper + #"sh -c 'curl -u "ci:$DEPLOY_KEY" https://x.test' extra"#, credentials: names) != nil)
    }

    @Test("CF-396 F6 round 4: %s passes only as printf's own format argument, not when printf appears elsewhere") func percentOnlyInPrintfFormat() {
        #expect(commandProblem(#"curl -H "Authorization: Bearer %s" https://x.test/printf"#) != nil)
        #expect(commandProblem(#"printf done; curl -H "Authorization: Bearer %s" https://x.test"#) != nil)
        #expect(commandProblem(#"sh -c 'printf "Authorization: Bearer %s" "$K" | curl -H @- https://x.test'"#) == nil)
    }

    @Test("CF-396 F7 round 4: $$ is the shell's PID, never the credential's expansion") func doubleDollar() {
        #expect(commandProblem(wrapper + #"sh -c './deploy "$$DEPLOY_KEY"'"#, credentials: ["DEPLOY_KEY"])?.contains("plain text") == true)
        #expect(!expandsOutsideSingleQuotes(#"echo "$$DEPLOY_KEY""#, name: "DEPLOY_KEY"))
        #expect(commandProblem(#"curl -H "Authorization: Bearer $$TOKEN" https://x.test"#) != nil)
    }

    @Test("CF-396 F9 round 4: a $ inside single quotes is plain text, in a header, after --user or in a URL") func singleQuotedDollar() {
        for leak in [#"curl -H 'Authorization: Bearer $TOKEN' https://x.test"#, #"curl -u 'ci:$PASS' https://x.test"#, #"git clone 'https://ci:$PASS@git.example.test/r.git'"#] {
            #expect(commandProblem(leak) != nil, "\(leak)")
        }
        #expect(commandProblem(#"curl -H "Authorization: Bearer $TOKEN" https://x.test"#) == nil)
    }

    @Test("CF-396 F9 strict: a Bearer value with a lone, trailing or escaped $ is a literal") func dollarNotExpanded() {
        for leak in [#"curl -H "Authorization: Bearer abc$" https://x.test"#, #"curl -H "Authorization: Bearer ab$1cd" https://x.test"#,
                     #"curl -H "Authorization: Bearer \$TOKEN" https://x.test"#, #"API_TOKEN="sk\$live" ./run.sh"#] {
            #expect(commandProblem(leak) != nil, "\(leak)")
        }
        #expect(commandProblem(#"curl -H "Authorization: Bearer $TOKEN" https://x.test"#) == nil)
    }

    @Test("CF-396 F7 strict: a script that also mentions the credential escaped is refused") func escapedMentionInScript() {
        let names: Set<String> = ["DEPLOY_KEY"]
        #expect(commandProblem(wrapper + #"sh -c 'test -n "$DEPLOY_KEY" && printf "\$DEPLOY_KEY"'"#, credentials: names)?.contains("plain text") == true)
        #expect(commandProblem(wrapper + #"sh -c './deploy --key-env DEPLOY_KEY "$DEPLOY_KEY"'"#, credentials: names)?.contains("plain text") == true)
        #expect(commandProblem(wrapper + #"sh -c 'test -n "$DEPLOY_KEY" && ./deploy'"#, credentials: names) == nil)
    }

    @Test("CF-396 F6 a % inside a literal value is still the secret; only a bare printf format is a reference") func percentInLiteral() {
        for leak in ["API_TOKEN='example%value' ./run.sh", #"API_TOKEN="$(cat ~/.k)" ./run.sh"#, #"API_TOKEN="ex%ample" ./run.sh"#, "deploy --password ab%cd",
                     #"curl -H "Authorization: Bearer ab%cd" https://x.test"#, "curl -u ana:pa%ss https://x.test", "git clone https://ana:pa%ss@git.example.test/r.git"] {
            #expect(commandProblem(leak) != nil, "\(leak)")
        }
        for fine in [#"sh -c 'printf "Authorization: Bearer %s" "$K" | curl -H @- https://x.test'"#, #"curl -H "Authorization: Bearer ${K}" https://x.test"#] {
            #expect(commandProblem(fine) == nil, "\(fine)")
        }
    }

    @Test("R106 one label matcher for brief, screen and answers; a trailing period doesn't count") func choices() {
        #expect(sameChoice("Round per line.", "round  per line"))
        #expect(!sameChoice("Round per line", "Round per invoice"))
        let r = parseBrief("=== REPLY ===\n{\"context\":\"c\",\"problem\":\"p\",\"ask\":\"a?\",\"options\":[{\"label\":\"Round per line\",\"leadsTo\":\"Totals match.\"}]}\n=== END ===", options: ["Round per line."])
        #expect(r.brief?.options.map(\.label) == ["Round per line."] && r.problems.isEmpty)
        #expect(leadsTo("round per line", in: r.brief) == "Totals match.")
    }

    @Test("R106 JSON and markers never reach the screen") func shown() {
        #expect(shownText("Plain old answer.") == "Plain old answer.")
        #expect(shownText("I read it.\n=== REPLY ===\n{bad\n=== END ===") == "I read it.")
        #expect(!shownText("=== REPLY ===\n{bad\n=== END ===").contains("REPLY"))
    }

    @Test("R106 follow-ups carry the answer rules; an answer in another shape is named") func followUps() {
        #expect(helperFollowUp("Why?").contains("verdict") && helperFollowUp("Why?").contains("120 words"))
        let r = decodeTalkAnswer("=== REPLY ===\n{\"context\":\"c\",\"blocks\":[{\"type\":\"note\",\"text\":\"n\"}]}\n=== END ===")
        #expect(r.blocks != nil && r.problems.contains { $0.contains("context") })
    }
}

private func decodeTalkAnswer(_ reply: String) -> (blocks: [ExplainBlock]?, problems: [String]) { answerBlocks(reply) }
