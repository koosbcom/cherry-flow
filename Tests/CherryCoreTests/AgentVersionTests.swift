import Foundation
import Testing
@testable import CherryCore

// CF-376: Settings ▸ Agent and the gate that refuses writes to an agent of another version. The real-agent tests (T44) are in
// Tests/CherryStoreTests/AppOnAgentTests.swift.

@Suite struct AgentVersionTests {
    static let catalog = "Sources/CherryFlow/Resources/Agent.xcstrings"
    static let gateFile = "Sources/CherryCore/AgentVersion.swift"

    @Test("S5 agentVersionCheck compares the app's version with the agent's") func check() {
        #expect(agentVersionCheck(app: "0.1.0", agent: "0.1.0") == .match)
        #expect(agentVersionCheck(app: "0.1.0", agent: " 0.1.0\n") == .match)
        #expect(agentVersionCheck(app: "0.1.0", agent: "0.2.0") == .mismatch(app: "0.1.0", agent: "0.2.0"))
        #expect(agentVersionCheck(app: "0.1.0", agent: nil) == .missing)
    }

    @Test("S5 /health's version, and an agent that answers without one") func health() {
        #expect(agentHealthVersion(Data(#"{"ok":true,"version":"0.1.0"}"#.utf8)) == "0.1.0")
        #expect(agentHealthVersion(Data(#"{"ok":true}"#.utf8)) == nil)
        let older = AgentWriteGate(app: "0.1.0") { _ in (200, Data(#"{"ok":true}"#.utf8)) }
        #expect(older.versionState() == .mismatch(app: "0.1.0", agent: "unknown"))
        let none = AgentWriteGate(app: "0.1.0") { _ in nil }
        #expect(none.versionState() == .missing)
    }

    @Test("S5 the warning text, in English and pt-BR") func text() throws {
        #expect(agentMismatchText(app: "0.1.0", agent: "0.2.0") == "Cherry Flow's background agent is version 0.2.0; this app is 0.1.0. Run the installer from Settings ▸ Agent.")
        let pt = try catalogHook("pt-BR")
        #expect(withCoreText(pt) { agentMismatchText(app: "0.1.0", agent: "0.2.0") } != agentMismatchText(app: "0.1.0", agent: "0.2.0"))
        #expect(withCoreText(pt) { agentMismatchText(app: "0.1.0", agent: "0.2.0") }.contains("0.2.0"))
    }

    @Test("S5 a refused write never reaches the transport; a read does") func gateOrder() throws {
        final class Sent: @unchecked Sendable { var targets: [String] = [] }
        let sent = Sent()
        let gate = AgentWriteGate(app: "0.1.0") { r in sent.targets.append(r.method + " " + r.target); return (200, Data(#"{"ok":true,"version":"0.2.0"}"#.utf8)) }
        let write = try #require(agentRoute(CherryWriter().comment(card: "CF-1", text: "x")))
        guard case .refused = gate.send(write) else { Issue.record("not refused"); return }
        #expect(sent.targets == ["GET /health"])
        let read = try #require(agentRoute(CherryWriter().comments(card: "CF-1")))
        guard case .answered = gate.send(read) else { Issue.record("read not sent"); return }
        #expect(sent.targets.count == 2 && sent.targets[1].hasPrefix("GET /1/cards/CF-1/actions"))
    }

    @Test("S5 the install output, cut to its last lines") func summary() {
        let out = "one\n\ntwo\nthree\nfour\nfive\n"
        #expect(agentInstallSummary(out) == "three\nfour\nfive")
        #expect(agentInstallSummary("  \n") == "")
    }

    @Test("every socket write goes through the gate") func everyWriteThroughGate() throws {
        // The only call to the socket from the app and CherryCore is inside AgentWriteGate; agentHTTP's own definition aside.
        var outside: [String] = []
        for file in swiftFiles("Sources/CherryFlow") + swiftFiles("Sources/CherryCore") where file != Self.gateFile {
            for (n, line) in try sourceLines(file).enumerated() {
                let code = line.trimmingCharacters(in: .whitespaces)
                if code.hasPrefix("//") || code.hasPrefix("///") { continue }
                if code.contains("agentHTTP(") && !code.contains("public func agentHTTP(") { outside.append("\(file):\(n + 1)") }
            }
        }
        #expect(outside == [])
        #expect(try sourceLines(Self.gateFile).contains { $0.contains("agentHTTP(") })
        // Web.agent is the app's one way to the socket; the iPad settings call it too.
        #expect(try sourceLines("Sources/CherryFlow/Services.swift").contains { $0.contains("AgentWriteGate(socket:") })
        #expect(try sourceLines("Sources/CherryFlow/AppModel+IPad11.swift").contains { $0.contains("Web.agent(socket:") })
    }

    @Test("S5 Agent.xcstrings is complete and the tab has no bare text") func localized() throws {
        let url = packageRoot.appendingPathComponent(Self.catalog)
        #expect(catalogProblems(try Data(contentsOf: url)) == [])
        #expect(try catalogStrings()["Agent"]?["probe"].flatMap { plainValue($0, "pt-BR") } == "Português (Brasil)")
        let lines = try agentTabLines()
        #expect(lines.count > 20)
        #expect(unlocalizedLiterals(in: lines) == [])
        #expect(untranslatedSentences(in: lines, allow: "Agent") == [])
        let model = try sourceLines("Sources/CherryFlow/AppModel+Agent17.swift")
        #expect(unlocalizedLiterals(in: model) == [])
        #expect(untranslatedSentences(in: model, allow: "Agent") == [])
    }

    /// The Agent tab's lines in SettingsView.swift, between its two markers.
    private func agentTabLines() throws -> [String] {
        let all = try sourceLines("Sources/CherryFlow/SettingsView.swift")
        guard let start = all.firstIndex(where: { $0.contains("// MARK: - Agent tab (CF-376)") }),
              let end = all.firstIndex(where: { $0.contains("// MARK: - End of the Agent tab") }), start < end else { return [] }
        return Array(all[start...end])
    }
}
