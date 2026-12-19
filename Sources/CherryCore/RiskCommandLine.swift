import Foundation

// CF-329: reads the arguments of the cherry-risk CLI, which the dispatcher calls. Kept out of main.swift so it is
// testable. Usage text is read by the dispatcher and by people at a terminal, so it stays English.

/// One cherry-risk call, after its arguments were read.
public enum RiskCommand: Equatable, Sendable {
    /// `refresh` or `gate`; the request's mode says which.
    case evaluate(RiskRequest)
    case merged(dir: String, card: String, prURL: String, head: String, mergeSha: String)
    case scanReverts(dir: String)
}

/// A wrong argument. `message` says what was wrong; `riskUsage` says how to call the tool.
public struct RiskUsageError: Error, Equatable, Sendable, CustomStringConvertible {
    public var message: String
    public init(_ message: String) { self.message = message }
    public var description: String { "\(message)\n\(riskUsage)" }
}

public let riskUsage = """
usage:
  cherry-risk refresh|gate --dir D --card C --pr URL --kind task|feature|stage|promote|single
      [--worktree P] [--verified-head SHA] [--allowed true|false]
      [--judge provider:model[:effort]] [--fallback-judge provider:model] [--overrides F]
  cherry-risk merged --dir D --card C --pr URL --head SHA --merge-sha M
  cherry-risk scan-reverts --dir D
"""

/// Turns the arguments after the program name into a command, or says what was wrong with them.
public func parseRiskCommand(_ args: [String]) -> Result<RiskCommand, RiskUsageError> {
    Result { try parseRiskCommandThrowing(args) }.mapError { $0 as? RiskUsageError ?? RiskUsageError("\($0)") }
}

private func parseRiskCommandThrowing(_ args: [String]) throws -> RiskCommand {
    guard let verb = args.first else { throw RiskUsageError("missing command") }
    let options: [String]
    switch verb {
    case "refresh", "gate":
        options = ["--dir", "--card", "--pr", "--kind", "--worktree", "--verified-head", "--allowed",
                   "--judge", "--fallback-judge", "--overrides"]
    case "merged": options = ["--dir", "--card", "--pr", "--head", "--merge-sha"]
    case "scan-reverts": options = ["--dir"]
    default: throw RiskUsageError("unknown command: \(verb)")
    }
    let values = try readOptions(Array(args.dropFirst()), allowed: Set(options))
    func required(_ name: String) throws -> String {
        guard let v = values[name], !v.isEmpty else { throw RiskUsageError("\(verb) needs \(name)") }
        return v
    }

    switch verb {
    case "scan-reverts":
        return .scanReverts(dir: try required("--dir"))
    case "merged":
        return .merged(dir: try required("--dir"), card: try required("--card"), prURL: try required("--pr"),
                       head: try required("--head"), mergeSha: try required("--merge-sha"))
    default:
        let dir = try required("--dir"), card = try required("--card"), pr = try required("--pr")
        let kind = try riskKind(try required("--kind"))
        var allowed: Bool?
        if let a = values["--allowed"] {
            switch a {
            case "true": allowed = true
            case "false": allowed = false
            default: throw RiskUsageError("--allowed takes true or false, not \(a)")
            }
        }
        return .evaluate(RiskRequest(
            mode: verb == "gate" ? .gate : .refresh, dir: dir,
            overridesPath: values["--overrides"] ?? riskDefaultOverridesPath, card: card, prURL: pr, kind: kind,
            worktree: values["--worktree"], verifiedHead: values["--verified-head"], allowed: allowed,
            judge: try values["--judge"].map { try riskPick($0, name: "--judge", effort: true) },
            fallback: try values["--fallback-judge"].map { try riskPick($0, name: "--fallback-judge", effort: false) }))
    }
}

/// Reads `--name value` pairs. Every option takes a value; a repeated or unknown option is an error.
private func readOptions(_ args: [String], allowed: Set<String>) throws -> [String: String] {
    var values: [String: String] = [:]
    var i = 0
    while i < args.count {
        let name = args[i]
        guard allowed.contains(name) else { throw RiskUsageError("unknown argument: \(name)") }
        guard i + 1 < args.count else { throw RiskUsageError("\(name) needs a value") }
        guard values[name] == nil else { throw RiskUsageError("\(name) given twice") }
        values[name] = args[i + 1]
        i += 2
    }
    return values
}

private func riskKind(_ word: String) throws -> RiskPRKind {
    switch word {
    case "task": .task
    case "feature": .featureBranch
    case "stage": .stage
    case "promote": .promote
    case "single": .single
    default: throw RiskUsageError("--kind takes task, feature, stage, promote or single, not \(word)")
    }
}

/// `provider:model`, plus `:effort` when `effort` is allowed.
private func riskPick(_ text: String, name: String, effort: Bool) throws -> ResolvedPick {
    let parts = text.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
    guard parts.count == 2 || (effort && parts.count == 3), !parts.contains(where: \.isEmpty) else {
        throw RiskUsageError("\(name) takes provider:model\(effort ? "[:effort]" : ""), not \(text)")
    }
    return ResolvedPick(provider: parts[0], model: parts[1], effort: parts.count == 3 ? parts[2] : nil)
}
