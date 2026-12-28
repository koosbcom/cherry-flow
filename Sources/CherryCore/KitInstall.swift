import Foundation

public enum KitInstallStep: Equatable, Sendable {
    case notInstalled, alreadyApplied, apply
}

public enum KitInstallResult: Equatable, Sendable {
    case notInstalled, alreadyApplied, applied, failed(String)
}

private let taskCloneMarker = """
import { randomUUID as cloneRunID } from "node:crypto";
import { renameSync as cloneRename, rmSync as cloneRemove, writeFileSync as cloneWrite } from "node:fs";
"""
private let taskClonePrompts = ["builder.md", "existingPr.md", "stage.md", "verifier.md", "verifierRecheck.md"]

private let nativeAgentsMarkers = [
    ("dispatcher.mjs", "t3: routedAgents({ native: agentCli(), legacy: t3Cli({ t3ctl: cfg.t3ctl }) })"),
    ("lib/providers.mjs", "async function refreshLimits()"),
    ("lib/overrides.mjs", "out.soleProvider = o.connectedProviders[0]"),
    ("lib/overrides.mjs", "an added business's WIP must be 1 to 20; ignored"),
    ("lib/engine.mjs", "async function waitForQuota(card, role, until)"),
    ("lib/engine.mjs", "async function liveSession(card, s, role, thread)"),
    // The decider and the groomer each start with full access, and a reply outside the closed format escalates whole (CF-638).
    ("lib/engine.mjs", #"card: s.shortLink, role: "decider", provider: who.provider, access: "full","#),
    ("lib/engine.mjs", #"card: c.shortLink, role: "decider", provider: who.provider, access: "full","#),
    ("lib/engine.mjs", #"const both = /(?<![\p{L}\p{M}\p{N}_])DECISION:/u.test(reply)"#),
    ("lib/engine.mjs", "characters, cut here. The whole text is in thread"),
    // The Trello cut keeps each surrogate pair (an emoji) whole.
    ("lib/engine.mjs", "const pairHalf = (i, high) =>"),
    // The Operator answers or escalates the decider's questions when the project's rule is on (CF-645).
    ("lib/engine.mjs", "async function operatorDone(card, s, d, text)"),
    ("lib/operator.mjs", "export function operatorOn(")
]

private func nativeAgentsInstalled(dispatcher: URL, kit: URL, files: FileManager) -> Bool {
    guard let adapter = files.contents(atPath: kit.appendingPathComponent("agents.mjs").path),
          files.contents(atPath: dispatcher.appendingPathComponent("lib/agents.mjs").path) == adapter else { return false }
    return nativeAgentsMarkers.allSatisfy { file, marker in
        guard let data = files.contents(atPath: dispatcher.appendingPathComponent(file).path) else { return false }
        return data.range(of: Data(marker.utf8)) != nil
    }
}

/// The kit's own revision line. An engine without it has an earlier kit, whatever its first lines say.
private func taskCloneRevision(_ kit: URL, _ files: FileManager) -> Substring? {
    files.contents(atPath: kit.appendingPathComponent("patch-engine.mjs").path)
        .flatMap { String(decoding: $0, as: UTF8.self).firstMatch(of: /\/\/ task-clone kit revision \d+/)?.output }
}

public func kitInstallPlan(dispatcher: URL, kit: URL, files: FileManager = .default) -> KitInstallStep {
    guard files.fileExists(atPath: dispatcher.path) else { return .notInstalled }
    if kit.lastPathComponent == "native-agents" {
        return nativeAgentsInstalled(dispatcher: dispatcher, kit: kit, files: files) ? .alreadyApplied : .apply
    }
    let engine = dispatcher.appendingPathComponent("lib/engine.mjs")
    guard let source = files.contents(atPath: engine.path), source.starts(with: taskCloneMarker.utf8),
          let revision = taskCloneRevision(kit, files), String(decoding: source, as: UTF8.self).contains(revision + "\n") else { return .apply }
    let prompts = dispatcher.appendingPathComponent("prompts")
    let replacements = kit.appendingPathComponent("prompts")
    let promptsMatch = taskClonePrompts.allSatisfy { name in
        guard let replacement = files.contents(atPath: replacements.appendingPathComponent(name).path) else { return false }
        return files.contents(atPath: prompts.appendingPathComponent(name).path) == replacement
    }
    return promptsMatch ? .alreadyApplied : .apply
}

public func applyKit(
    dispatcher: URL, kit: URL, node: String?, runner: CommandRunner, files: FileManager = .default
) -> KitInstallResult {
    switch kitInstallPlan(dispatcher: dispatcher, kit: kit, files: files) {
    case .notInstalled: return .notInstalled
    case .alreadyApplied: return .alreadyApplied
    case .apply: break
    }
    guard let node else { return .failed(coreText("Node.js was not found.", table: "Shell")) }

    let engine = ("patch-engine.mjs", dispatcher.appendingPathComponent("lib/engine.mjs"))
    let prompts = ("install-prompts.mjs", dispatcher.appendingPathComponent("prompts"))
    let commands = kit.lastPathComponent == "native-agents" ? [("patch-dispatcher.mjs", dispatcher)] : [engine, prompts]
    for mode in ["check", "apply"] {
        for (script, target) in commands {
            let command = [node, kit.appendingPathComponent(script).path, mode, target.path]
            let result = runner.run(command, in: dispatcher)
            guard result.status == 0 else {
                let output = result.err.isEmpty ? result.out : result.err
                let reason = output.split(whereSeparator: \.isNewline).joined(separator: " ")
                let detail = reason.isEmpty ? coreText("Process exited with code %lld.", table: "Shell", Int64(result.status)) : reason
                return .failed("\(script) \(mode): \(detail)")
            }
        }
    }
    return .applied
}
