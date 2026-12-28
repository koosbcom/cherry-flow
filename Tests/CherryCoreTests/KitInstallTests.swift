import Foundation
import Testing
@testable import CherryCore

private final class FakeRunner: CommandRunner, @unchecked Sendable {
    var commands: [[String]] = []
    var failure: [String]?

    func run(_ args: [String], in dir: URL) -> CommandResult {
        commands.append(args)
        if args == failure {
            return CommandResult(status: 1, out: "", err: "Unexpected source\n")
        }
        return CommandResult(status: 0, out: "", err: "")
    }
}

private let realNode = ToolPaths.locate("node", in: ToolPaths.standardRoots)

@Suite struct KitInstallTests {
    @Test(.enabled(if: realNode != nil, "Node is required to exercise the real kit"))
    func nativeAgentsPlanRecognizesMissingPendingAndInstalledDispatcher() throws {
        try withFixture { fixture in
            let kit = fixture.kit.deletingLastPathComponent().appendingPathComponent("native-agents")
            let dispatcher = fixture.dispatcher
            #expect(kitInstallPlan(dispatcher: dispatcher, kit: kit) == .apply)
            for name in ["dispatcher.mjs", "lib/overrides.mjs", "lib/providers.mjs", "lib/engine.mjs"] {
                let installed = try Data(contentsOf: kit.appendingPathComponent("fixtures/" + name))
                try installed.write(to: dispatcher.appendingPathComponent(name))
            }
            let node = try #require(realNode)
            #expect(applyKit(dispatcher: dispatcher, kit: kit, node: node, runner: ProcessRunner()) == .applied)
            #expect(kitInstallPlan(dispatcher: dispatcher, kit: kit) == .alreadyApplied)
            try FileManager.default.removeItem(at: dispatcher)
            #expect(kitInstallPlan(dispatcher: dispatcher, kit: kit) == .notInstalled)
        }
    }

    @Test("kitInstallPlan reapplies without the decider marker")
    func nativeAgentsPlanReappliesWithoutTheDeciderMarker() throws {
        try withFixture { fixture in
            let kit = fixture.kit.deletingLastPathComponent().appendingPathComponent("native-agents")
            let dispatcher = fixture.dispatcher
            // A dispatcher with today's kit, written by hand so the test needs no Node: the adapter and every marker.
            try Data(contentsOf: kit.appendingPathComponent("agents.mjs")).write(to: dispatcher.appendingPathComponent("lib/agents.mjs"))
            let decider = #"card: s.shortLink, role: "decider", provider: who.provider, access: "full","#
            let groomer = #"card: c.shortLink, role: "decider", provider: who.provider, access: "full","#
            let installed = [
                "dispatcher.mjs": "t3: routedAgents({ native: agentCli(), legacy: t3Cli({ t3ctl: cfg.t3ctl }) })\n",
                "lib/providers.mjs": "async function refreshLimits()\n",
                "lib/overrides.mjs": "out.soleProvider = o.connectedProviders[0]\nan added business's WIP must be 1 to 20; ignored\n",
                "lib/engine.mjs": """
                async function waitForQuota(card, role, until)
                async function liveSession(card, s, role, thread)
                \(decider) model: who.model,
                \(groomer) model: who.model,
                const both = /(?<![\\p{L}\\p{M}\\p{N}_])DECISION:/u.test(reply) && /(?<![\\p{L}\\p{M}\\p{N}_])ESCALATE:/u.test(reply);
                characters, cut here. The whole text is in thread
                const pairHalf = (i, high) => (text.charCodeAt(i) & 0xfc00) === (high ? 0xd800 : 0xdc00);
                async function operatorDone(card, s, d, text) {

                """,
                "lib/operator.mjs": "export function operatorOn({ support, repo, business }) {\n",
            ]
            func write(_ files: [String: String]) throws {
                for (name, text) in files { try text.write(to: dispatcher.appendingPathComponent(name), atomically: true, encoding: .utf8) }
            }
            try write(installed)
            #expect(kitInstallPlan(dispatcher: dispatcher, kit: kit) == .alreadyApplied)
            let engine = try #require(installed["lib/engine.mjs"])
            // Each part on its own: only the decider's access, only the groomer's, the verdict, the whole escalation, the emoji-safe cut.
            let earlier = [
                engine.replacingOccurrences(of: decider, with: #"card: s.shortLink, role: "decider", provider: who.provider,"#),
                engine.replacingOccurrences(of: groomer, with: #"card: c.shortLink, role: "decider", provider: who.provider,"#),
                engine.replacingOccurrences(of: #"const both = /(?<![\p{L}\p{M}\p{N}_])DECISION:/u.test(reply)"#,
                                            with: #"const both = /(?<![A-Za-z0-9_])DECISION:/.test(reply)"#),
                engine.replacingOccurrences(of: "characters, cut here. The whole text is in thread",
                                            with: "characters cut here. The whole reply is in thread"),
                engine.replacingOccurrences(of: "const pairHalf = (i, high) =>", with: ""),
            ]
            for text in earlier {
                #expect(text != engine)
                try write(["lib/engine.mjs": text])
                #expect(kitInstallPlan(dispatcher: dispatcher, kit: kit) == .apply)
            }
            try write(installed)
            try Data("// the adapter before CF-638\n".utf8).write(to: dispatcher.appendingPathComponent("lib/agents.mjs"))
            #expect(kitInstallPlan(dispatcher: dispatcher, kit: kit) == .apply)
        }
    }

    @Test("kitInstallPlan reapplies without the Operator marker")
    func nativeAgentsPlanReappliesWithoutTheOperatorMarker() throws {
        try withFixture { fixture in
            let kit = fixture.kit.deletingLastPathComponent().appendingPathComponent("native-agents")
            let dispatcher = fixture.dispatcher
            // A dispatcher with the CF-638 kit, written by hand: the adapter and every marker before the Operator.
            try Data(contentsOf: kit.appendingPathComponent("agents.mjs")).write(to: dispatcher.appendingPathComponent("lib/agents.mjs"))
            let earlierEngine = """
            async function waitForQuota(card, role, until)
            async function liveSession(card, s, role, thread)
            card: s.shortLink, role: "decider", provider: who.provider, access: "full", model: who.model,
            card: c.shortLink, role: "decider", provider: who.provider, access: "full", model: who.model,
            const both = /(?<![\\p{L}\\p{M}\\p{N}_])DECISION:/u.test(reply) && /(?<![\\p{L}\\p{M}\\p{N}_])ESCALATE:/u.test(reply);
            characters, cut here. The whole text is in thread
            const pairHalf = (i, high) => (text.charCodeAt(i) & 0xfc00) === (high ? 0xd800 : 0xdc00);

            """
            let files = [
                "dispatcher.mjs": "t3: routedAgents({ native: agentCli(), legacy: t3Cli({ t3ctl: cfg.t3ctl }) })\n",
                "lib/providers.mjs": "async function refreshLimits()\n",
                "lib/overrides.mjs": "out.soleProvider = o.connectedProviders[0]\nan added business's WIP must be 1 to 20; ignored\n",
                "lib/engine.mjs": earlierEngine,
            ]
            for (name, text) in files {
                try text.write(to: dispatcher.appendingPathComponent(name), atomically: true, encoding: .utf8)
            }
            #expect(kitInstallPlan(dispatcher: dispatcher, kit: kit) == .apply)
            // The module alone is not enough: the engine needs the Operator's step too.
            let module = dispatcher.appendingPathComponent("lib/operator.mjs")
            try "export function operatorOn({ support, repo, business }) {\n".write(to: module, atomically: true, encoding: .utf8)
            #expect(kitInstallPlan(dispatcher: dispatcher, kit: kit) == .apply)
            let engine = dispatcher.appendingPathComponent("lib/engine.mjs")
            try (earlierEngine + "async function operatorDone(card, s, d, text) {\n").write(to: engine, atomically: true, encoding: .utf8)
            #expect(kitInstallPlan(dispatcher: dispatcher, kit: kit) == .alreadyApplied)
            // Nor the engine without the module.
            try FileManager.default.removeItem(at: module)
            #expect(kitInstallPlan(dispatcher: dispatcher, kit: kit) == .apply)
        }
    }

    @Test func missingDispatcherDoesNotRunAnything() throws {
        try withFixture { fixture in
            let runner = FakeRunner()
            try FileManager.default.removeItem(at: fixture.dispatcher)
            #expect(fixture.plan == .notInstalled)
            #expect(fixture.install(runner, node: nil) == .notInstalled)
            #expect(runner.commands.isEmpty)
        }
    }

    @Test func checksBothPartsBeforeApplying() throws {
        try withFixture { fixture in
            let runner = FakeRunner()
            #expect(fixture.plan == .apply)
            #expect(fixture.install(runner) == .applied)
            #expect(runner.commands == [fixture.engineCheck, fixture.promptsCheck, fixture.engineApply, fixture.promptsApply])
        }
    }

    @Test func missingNodeExplainsWhyTheKitCannotBeApplied() throws {
        try withFixture { fixture in
            let runner = FakeRunner()
            #expect(fixture.install(runner, node: nil) == .failed("Node.js was not found."))
            #expect(runner.commands.isEmpty)
        }
    }

    @Test func engineCheckFailureStopsInstallation() throws {
        try withFixture { fixture in
            let runner = FakeRunner()
            runner.failure = fixture.engineCheck
            #expect(fixture.install(runner) == .failed("patch-engine.mjs check: Unexpected source"))
            #expect(runner.commands == [fixture.engineCheck])
        }
    }

    @Test func promptCheckFailureStopsInstallationBeforeAnyApply() throws {
        try withFixture { fixture in
            let runner = FakeRunner()
            runner.failure = fixture.promptsCheck
            #expect(fixture.install(runner) == .failed("install-prompts.mjs check: Unexpected source"))
            #expect(runner.commands == [fixture.engineCheck, fixture.promptsCheck])
        }
    }

    @Test func matchingEngineAndPromptsDoNotRunAnything() throws {
        try withFixture { fixture in
            try fixture.markInstalled()
            let runner = FakeRunner()
            #expect(fixture.plan == .alreadyApplied)
            #expect(fixture.install(runner, node: nil) == .alreadyApplied)
            #expect(runner.commands.isEmpty)

            try Data("different prompt".utf8).write(to: fixture.prompts.appendingPathComponent("stage.md"))
            #expect(fixture.plan == .apply)
        }
    }

    @Test(.enabled(if: realNode != nil, "Node is required to exercise the real kit"))
    func realKitBacksUpEngineAndReopensWithoutWriting() throws {
        try withFixture { fixture in
            let node = try #require(realNode)
            let runner = ProcessRunner()
            let original = try Data(contentsOf: fixture.engine)
            #expect(fixture.install(runner, node: node) == .applied)
            let installed = try Data(contentsOf: fixture.engine)
            #expect(installed != original)
            let backup = fixture.engine.appendingPathExtension("before-task-clone")
            #expect(try Data(contentsOf: backup) == original)

            let files = FileManager.default
            let dates = try files.attributesOfItem(atPath: fixture.engine.path)
            let backupDates = try files.attributesOfItem(atPath: backup.path)
            #expect(fixture.install(runner, node: node) == .alreadyApplied)
            #expect(try Data(contentsOf: fixture.engine) == installed)
            #expect(try Data(contentsOf: backup) == original)
            #expect(try files.attributesOfItem(atPath: fixture.engine.path)[.modificationDate] as? Date == dates[.modificationDate] as? Date)
            #expect(try files.attributesOfItem(atPath: backup.path)[.modificationDate] as? Date == backupDates[.modificationDate] as? Date)
        }
    }

    @Test("an engine with an earlier revision of the kit is upgraded, once", .enabled(if: realNode != nil, "Node is required to exercise the real kit"))
    func earlierRevisionIsUpgraded() throws {
        try withFixture { fixture in
            let node = try #require(realNode)
            #expect(fixture.install(ProcessRunner(), node: node) == .applied)
            let current = try String(contentsOf: fixture.engine, encoding: .utf8)
            // What the app installed before: the same first lines and prompts, without the waits this revision ends.
            let start = try #require(current.range(of: "  // task-clone kit revision"))
            let end = try #require(current.range(of: "  async function cloneCommand(args) {"))
            let earlier = current.replacingCharacters(in: start.lowerBound..<end.lowerBound, with: "")
                .replacingOccurrences(of: "const r = await builderResult(s, reply);", with: "const r = parseResult(reply);")
            try earlier.write(to: fixture.engine, atomically: true, encoding: .utf8)
            #expect(fixture.plan == .apply)
            #expect(fixture.install(ProcessRunner(), node: node) == .applied)
            #expect(try String(contentsOf: fixture.engine, encoding: .utf8) == current)
            #expect(fixture.plan == .alreadyApplied)
        }
    }

    @Test(.enabled(if: realNode != nil, "Node is required to exercise the real kit"))
    func realPromptCheckRefusesToWriteAnEngineBackup() throws {
        try withFixture { fixture in
            let node = try #require(realNode)
            let original = try Data(contentsOf: fixture.engine)
            let stage = fixture.prompts.appendingPathComponent("stage.md")
            let incompatible = Data("locally edited stage prompt".utf8)
            try incompatible.write(to: stage)

            let result = fixture.install(ProcessRunner(), node: node)
            guard case .failed(let reason) = result else {
                Issue.record("Expected the prompt check to fail")
                return
            }
            #expect(reason.contains("install-prompts.mjs check: stage.md"))
            #expect(try Data(contentsOf: fixture.engine) == original)
            #expect(try Data(contentsOf: stage) == incompatible)
            #expect(!FileManager.default.fileExists(atPath: fixture.engine.appendingPathExtension("before-task-clone").path))
        }
    }

    private func withFixture(_ body: (KitFixture) throws -> Void) throws {
        let files = FileManager.default
        let folder = files.temporaryDirectory.appendingPathComponent("task clone " + UUID().uuidString)
        defer { try? files.removeItem(at: folder) }
        try body(KitFixture(dispatcher: folder))
    }
}

private struct KitFixture {
    let dispatcher: URL
    let kit = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("kits/task-clone")
    let node = "/somewhere/bin/node"

    var engine: URL { dispatcher.appendingPathComponent("lib/engine.mjs") }
    var prompts: URL { dispatcher.appendingPathComponent("prompts") }
    var plan: KitInstallStep { kitInstallPlan(dispatcher: dispatcher, kit: kit, files: .default) }

    init(dispatcher: URL) throws {
        self.dispatcher = dispatcher
        let files = FileManager.default
        try files.createDirectory(at: engine.deletingLastPathComponent(), withIntermediateDirectories: true)
        try files.copyItem(at: kit.appendingPathComponent("fixtures/engine.mjs"), to: engine)
        // `cp -R`, not copyItem: on Linux, copyItem also copies the folder's attributes and fails with EPERM when another user
        // owns the checkout, as in CI.
        let copy = ProcessRunner().run(["cp", "-R", kit.appendingPathComponent("prompts").path, prompts.path], in: dispatcher)
        try #require(copy.status == 0, "cp: \(copy.err)")
    }

    var engineCheck: [String] { command("patch-engine.mjs", "check", engine) }
    var engineApply: [String] { command("patch-engine.mjs", "apply", engine) }
    var promptsCheck: [String] { command("install-prompts.mjs", "check", prompts) }
    var promptsApply: [String] { command("install-prompts.mjs", "apply", prompts) }

    private func command(_ script: String, _ mode: String, _ destination: URL) -> [String] {
        [node, kit.appendingPathComponent(script).path, mode, destination.path]
    }

    func install(_ runner: CommandRunner, node: String? = "/somewhere/bin/node") -> KitInstallResult {
        applyKit(dispatcher: dispatcher, kit: kit, node: node, runner: runner, files: .default)
    }

    func markInstalled() throws {
        let marker = """
        import { randomUUID as cloneRunID } from "node:crypto";
        import { renameSync as cloneRename, rmSync as cloneRemove, writeFileSync as cloneWrite } from "node:fs";
        """
        let script = try String(contentsOf: kit.appendingPathComponent("patch-engine.mjs"), encoding: .utf8)
        let revision = try #require(script.firstMatch(of: /\/\/ task-clone kit revision \d+/)?.output)
        try Data((marker + "\n" + revision + "\n").utf8).write(to: engine)
    }
}
