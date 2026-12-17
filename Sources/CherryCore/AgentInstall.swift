// CF-370: `cherry-agent install` and `uninstall`. A plain launchd job, signed ad hoc (decision 13); SMAppService comes later.
import Foundation

/// The neutral label of the agent's LaunchAgent. An older label to migrate from comes in by argument only.
public let agentLabel = "dev.cherryflow.agent"

/// One thing install or uninstall does. Plans are lists of these, so tests read them before anything runs.
public enum InstallStep: Equatable, Sendable {
    /// `launchctl bootout <target>`. Not loaded is fine.
    case bootout(String)
    /// Polls the pid until it is gone; still alive after `seconds` stops the run.
    case waitGone(pid: Int32, seconds: Int)
    case rename(from: String, to: String)
    case makeFolder(String)
    /// Replaces the file at `to` with a copy of `from`.
    case copy(from: String, to: String)
    case writePlist(path: String, contents: String)
    case bootstrap(domain: String, plist: String)
    /// `launchctl kickstart -k <target>`.
    case kickstart(String)
    case remove(String)

    /// The files and folders the step touches.
    public var paths: [String] {
        switch self {
        case .bootout, .waitGone, .kickstart: []
        case .rename(let a, let b), .copy(let a, let b): [a, b]
        case .makeFolder(let p), .remove(let p), .writePlist(let p, _), .bootstrap(_, let p): [p]
        }
    }
}

/// What launchd has loaded under a label: its pid when running, and the version the installed copy reports.
public struct InstalledAgent: Equatable, Sendable {
    public var pid: Int32?
    public var version: String?
    public init(pid: Int32?, version: String?) { self.pid = pid; self.version = version }
}

/// The older agent to stop and set aside before the new one loads.
public struct MigratingAgent: Equatable, Sendable {
    public var label: String
    public var pid: Int32?
    public init(label: String, pid: Int32?) { self.label = label; self.pid = pid }
}

public enum InstallResult: Equatable, Sendable {
    case done
    case failed(String)
}

/// Where the installed copy of the agent lives; the plist points here, not into the app, so moving the app keeps it running.
public func installedAgentPath(home: URL) -> String {
    home.appendingPathComponent("Library/Application Support/Cherry Flow/bin/cherry-agent").path
}

public func launchAgentPlist(label: String, home: URL) -> String {
    home.appendingPathComponent("Library/LaunchAgents/\(label).plist").path
}

/// Seconds to wait for a stopped agent to exit.
let agentExitWait = 10

/// Install or update. A loaded agent of any version is booted out and waited for first, so two never run at once.
public func installPlan(uid: Int, home: URL, appAgent: String, running: InstalledAgent?,
                        label: String = agentLabel, migrating: MigratingAgent? = nil) -> [InstallStep] {
    let domain = "gui/\(uid)"
    var steps: [InstallStep] = []
    if let old = migrating {
        steps.append(.bootout("\(domain)/\(old.label)"))
        if let pid = old.pid { steps.append(.waitGone(pid: pid, seconds: agentExitWait)) }
        let oldPlist = launchAgentPlist(label: old.label, home: home)
        steps.append(.rename(from: oldPlist, to: oldPlist + ".migrated"))
    }
    if let running {
        steps.append(.bootout("\(domain)/\(label)"))
        if let pid = running.pid { steps.append(.waitGone(pid: pid, seconds: agentExitWait)) }
    }
    let copy = installedAgentPath(home: home)
    let plist = launchAgentPlist(label: label, home: home)
    let logs = home.appendingPathComponent("Library/Logs/Cherry Flow").path
    steps += [
        .makeFolder((copy as NSString).deletingLastPathComponent),
        .copy(from: appAgent, to: copy),
        .makeFolder((plist as NSString).deletingLastPathComponent),
        .makeFolder(logs),
        .writePlist(path: plist, contents: agentPlist(label: label, program: copy, logs: logs)),
        .bootstrap(domain: domain, plist: plist),
        .kickstart("\(domain)/\(label)"),
    ]
    return steps
}

/// Stops the agent and removes its plist. The database, its backups and the copied binary stay.
public func uninstallPlan(uid: Int, home: URL, label: String = agentLabel) -> [InstallStep] {
    [.bootout("gui/\(uid)/\(label)"), .remove(launchAgentPlist(label: label, home: home))]
}

/// Why `--migrate-label` can't be used with this pair, or nil when it can.
public func migrationProblem(label: String, migrate: String) -> String? {
    for l in [label, migrate] where !isLaunchdLabel(l) { return "not a launchd label: \(l)" }
    return label == migrate ? "--migrate-label must differ from the label (\(label))" : nil
}

/// Letters, digits, dots, dashes and underscores; never a path.
public func isLaunchdLabel(_ s: String) -> Bool {
    !s.isEmpty && !s.contains("..") && !s.hasPrefix(".") && s.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "._-".contains($0)) }
}

/// The LaunchAgent. PATH is the agent's own (CF-363), because launchd gives a job only /usr/bin:/bin:/usr/sbin:/sbin.
/// --remote-port 47821 is where `tailscale serve` points for the iPad; it listens on 127.0.0.1 only.
public func agentPlist(label: String, program: String, logs: String) -> String {
    func s(_ v: String) -> String { "<string>\(xmlEscaped(v))</string>" }
    let log = (logs as NSString).appendingPathComponent("agent.log")
    return """
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0">
    <dict>
    \t<key>Label</key>
    \t\(s(label))
    \t<key>Program</key>
    \t\(s(program))
    \t<key>ProgramArguments</key>
    \t<array>
    \t\t\(s(program))
    \t\t\(s("serve"))
    \t\t\(s("--remote-port"))
    \t\t\(s("47821"))
    \t</array>
    \t<key>KeepAlive</key>
    \t<true/>
    \t<key>RunAtLoad</key>
    \t<true/>
    \t<key>EnvironmentVariables</key>
    \t<dict>
    \t\t<key>PATH</key>
    \t\t\(s(ToolPaths.agentPath))
    \t</dict>
    \t<key>StandardOutPath</key>
    \t\(s(log))
    \t<key>StandardErrorPath</key>
    \t\(s(log))
    </dict>
    </plist>

    """
}

func xmlEscaped(_ s: String) -> String {
    s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
        .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
}

extension ToolPaths {
    /// The PATH the agent runs with, from the standard roots alone (no lookups), so the plist is the same on every Mac.
    public static var agentPath: String {
        var seen = Set<String>()
        return (standardRoots + ["/bin"]).filter { seen.insert($0).inserted }.joined(separator: ":")
    }
}

/// What launchd has under the label, or nil when nothing is loaded. The version comes from the installed copy.
public func installedAgent(label: String, uid: Int, home: URL, runner: CommandRunner) -> InstalledAgent? {
    let printed = runner.run(["/bin/launchctl", "print", "gui/\(uid)/\(label)"], in: home)
    guard printed.status == 0 else { return nil }
    let pid = printed.out.split(separator: "\n").lazy.compactMap { line -> Int32? in
        let parts = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
        return parts.count == 2 && parts[0] == "pid" ? Int32(parts[1]) : nil
    }.first
    let v = runner.run([installedAgentPath(home: home), "--version"], in: home)
    let version = v.status == 0 ? v.out.trimmingCharacters(in: .whitespacesAndNewlines) : nil
    return InstalledAgent(pid: pid, version: version?.isEmpty == false ? version : nil)
}

/// Runs the steps in order and stops at the first failure. launchctl and the pid check go through `runner`; files through FileManager.
public func runInstall(_ steps: [InstallStep], runner: CommandRunner, sleep: (Double) -> Void,
                       log: (String) -> Void = { _ in }) -> InstallResult {
    let fm = FileManager.default
    let here = URL(fileURLWithPath: "/")
    func launchctl(_ args: [String], name: String) -> InstallResult {
        let r = runner.run(["/bin/launchctl"] + args, in: here)
        if r.status == 0 { return .done }
        let why = (r.err.isEmpty ? r.out : r.err).trimmingCharacters(in: .whitespacesAndNewlines)
        return .failed("launchctl \(name) failed (\(r.status)): \(why)")
    }
    for step in steps {
        do {
            switch step {
            case .bootout(let target):
                // Not loaded answers non-zero; that is the state we want.
                _ = runner.run(["/bin/launchctl", "bootout", target], in: here)
                log("bootout \(target)")
            case .waitGone(let pid, let seconds):
                let tick = 0.5
                var waited = 0.0
                while runner.run(["/bin/kill", "-0", String(pid)], in: here).status == 0 {
                    if waited >= Double(seconds) { return .failed("old agent still running (pid \(pid)); nothing changed") }
                    sleep(tick)
                    waited += tick
                }
            case .rename(let from, let to):
                guard fm.fileExists(atPath: from) else { continue }
                if fm.fileExists(atPath: to) { try fm.removeItem(atPath: to) }
                try fm.moveItem(atPath: from, toPath: to)
                log("moved \(from) to \(to)")
            case .makeFolder(let path):
                try fm.createDirectory(atPath: path, withIntermediateDirectories: true)
            case .copy(let from, let to):
                // Running the installed copy itself: nothing to swap.
                if URL(fileURLWithPath: from).standardizedFileURL == URL(fileURLWithPath: to).standardizedFileURL { continue }
                let fresh = to + ".new"
                if fm.fileExists(atPath: fresh) { try fm.removeItem(atPath: fresh) }
                try fm.copyItem(atPath: from, toPath: fresh)
                try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fresh)
                if fm.fileExists(atPath: to) { try fm.removeItem(atPath: to) }
                try fm.moveItem(atPath: fresh, toPath: to)
                log("copied the agent to \(to)")
            case .writePlist(let path, let contents):
                try Data(contents.utf8).write(to: URL(fileURLWithPath: path), options: .atomic)
                log("wrote \(path)")
            case .bootstrap(let domain, let plist):
                if case .failed(let why) = launchctl(["bootstrap", domain, plist], name: "bootstrap \(domain)") { return .failed(why) }
                log("bootstrap \(domain) \(plist)")
            case .kickstart(let target):
                if case .failed(let why) = launchctl(["kickstart", "-k", target], name: "kickstart -k \(target)") { return .failed(why) }
                log("kickstart \(target)")
            case .remove(let path):
                if fm.fileExists(atPath: path) { try fm.removeItem(atPath: path) }
                log("removed \(path)")
            }
        } catch {
            return .failed("\(step): \(error.localizedDescription)")
        }
    }
    return .done
}
