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
        .writePlist(path: plist, contents: agentPlist(label: label, program: copy, logs: logs, home: home.path)),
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
public func agentPlist(label: String, program: String, logs: String, home: String) -> String {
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
    \t\t\(s(ToolPaths.agentPath(home: home)))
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
    /// The PATH the agent runs with: `toolSearchRoots` without the shell's PATH (no lookups), then /bin.
    public static func agentPath(home: String) -> String {
        var seen = Set<String>()
        return (toolSearchRoots(home: home, path: "", includeNpmGlobal: false) + ["/bin"]).filter { seen.insert($0).inserted }.joined(separator: ":")
    }
}

/// launchctl or a probe answered something other than yes or no.
public struct InstallFailure: Error, Equatable, Sendable {
    public var message: String
    public init(_ message: String) { self.message = message }
}

/// What `launchctl print` says about one job.
enum LaunchdJob: Equatable {
    case absent
    case loaded(pid: Int32?)
    case unreadable(String)
}

func reason(_ r: CommandResult) -> String { (r.err.isEmpty ? r.out : r.err).trimmingCharacters(in: .whitespacesAndNewlines) }

/// Absent only when launchctl says it can't find the service (113); any other failure is unknown, not absent.
func launchdJob(_ target: String, runner: CommandRunner, in dir: URL) -> LaunchdJob {
    let r = runner.run(["/bin/launchctl", "print", target], in: dir)
    if r.status == 0 {
        let pid = r.out.split(separator: "\n").lazy.compactMap { line -> Int32? in
            let parts = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            return parts.count == 2 && parts[0] == "pid" ? Int32(parts[1]) : nil
        }.first
        return .loaded(pid: pid)
    }
    if r.status == 113 || (r.err + r.out).contains("Could not find service") { return .absent }
    return .unreadable("launchctl print \(target) failed (\(r.status)): \(reason(r))")
}

/// What launchd has under the label, or nil when nothing is loaded. The version comes from the installed copy.
/// Throws when launchctl can't say, so a failed read is never taken for "not loaded".
public func installedAgent(label: String, uid: Int, home: URL, runner: CommandRunner) throws -> InstalledAgent? {
    switch launchdJob("gui/\(uid)/\(label)", runner: runner, in: home) {
    case .absent: return nil
    case .unreadable(let why): throw InstallFailure(why)
    case .loaded(let pid):
        let v = runner.run([installedAgentPath(home: home), "--version"], in: home)
        let version = v.status == 0 ? v.out.trimmingCharacters(in: .whitespacesAndNewlines) : nil
        return InstalledAgent(pid: pid, version: version?.isEmpty == false ? version : nil)
    }
}

/// `path` made absolute against `cwd`, with symlinks resolved, when it is a runnable file (not a folder); nil otherwise.
public func resolvedAgentBinary(_ path: String, cwd: String) -> String? {
    let url = (path.hasPrefix("/") ? URL(fileURLWithPath: path) : URL(fileURLWithPath: cwd).appendingPathComponent(path))
        .standardizedFileURL.resolvingSymlinksInPath()
    var folder: ObjCBool = false
    guard FileManager.default.fileExists(atPath: url.path, isDirectory: &folder), !folder.boolValue,
          FileManager.default.isExecutableFile(atPath: url.path) else { return nil }
    return url.path
}

/// The first of `names` given with no value (last argument, empty, or followed by another option), as an error line.
public func missingValue(_ args: [String], names: [String]) -> String? {
    for (i, a) in args.enumerated() where names.contains(a) {
        if i + 1 >= args.count || args[i + 1].isEmpty || args[i + 1].hasPrefix("--") { return "\(a) needs a value" }
    }
    return nil
}

/// Runs the steps in order and stops at the first failure. Every command (launchctl, kill -0, mkdir, cp, chmod, mv, rm) goes through
/// `runner`; only the plist text is written by FileManager, to a temporary file that `mv` then puts in place.
/// `now` is a monotonic clock in seconds; waits are measured on it, so slow probes count toward the limit.
public func runInstall(_ steps: [InstallStep], runner: CommandRunner, sleep: (Double) -> Void,
                       now: () -> Double = { ProcessInfo.processInfo.systemUptime },
                       log: (String) -> Void = { _ in }) -> InstallResult {
    let fm = FileManager.default
    let here = URL(fileURLWithPath: "/")
    let tick = 0.5
    func command(_ args: [String]) -> String? {
        let r = runner.run(args, in: here)
        let shown = args[0] == "/bin/sh" ? "writing \(args.last ?? "")" : "\((args[0] as NSString).lastPathComponent) \(args.dropFirst().joined(separator: " "))"
        return r.status == 0 ? nil : "\(shown) failed (\(r.status)): \(reason(r))"
    }
    func launchctl(_ args: [String], name: String) -> String? {
        let r = runner.run(["/bin/launchctl"] + args, in: here)
        return r.status == 0 ? nil : "launchctl \(name) failed (\(r.status)): \(reason(r))"
    }
    /// A path next to `path`, unique to this run, so two installs never share a temporary file.
    func temporary(_ path: String) -> String { path + ".\(UUID().uuidString).tmp" }
    // The binary to copy must be an absolute path to a runnable file, checked before any job is stopped.
    for case .copy(let from, _) in steps where !from.hasPrefix("/") || resolvedAgentBinary(from, cwd: "/") == nil {
        return .failed("no agent binary at \(from); nothing changed")
    }
    for step in steps {
        switch step {
        case .bootout(let target):
            let out = runner.run(["/bin/launchctl", "bootout", target], in: here)
            // Go on only once launchctl confirms the job is gone. A failed bootout of a job that is still there stops at once.
            let start = now(), limit = Double(agentExitWait)
            while true {
                let job = launchdJob(target, runner: runner, in: here)
                let elapsed = now() - start
                // An answer that came back after the limit is too late to act on.
                if elapsed > limit { return .failed("\(target) is still loaded after bootout; nothing changed") }
                switch job {
                case .absent: break
                case .unreadable(let why): return .failed("\(why); nothing changed")
                case .loaded:
                    if out.status != 0 { return .failed("launchctl bootout \(target) failed (\(out.status)): \(reason(out)); nothing changed") }
                    if elapsed >= limit { return .failed("\(target) is still loaded after bootout; nothing changed") }
                    sleep(min(tick, limit - elapsed))
                    continue
                }
                break
            }
            log("bootout \(target)")
        case .waitGone(let pid, let seconds):
            let start = now(), limit = Double(seconds)
            while true {
                let r = runner.run(["/bin/kill", "-0", String(pid)], in: here)
                let elapsed = now() - start
                // A "gone" that arrives after the limit doesn't count: the pid was still there when time ran out.
                if elapsed > limit { return .failed("old agent still running (pid \(pid)); nothing changed") }
                if r.status != 0 {
                    // Only "No such process" means gone; "Operation not permitted" and the like mean it can't be told.
                    if (r.err + r.out).contains("No such process") { break }
                    return .failed("could not check pid \(pid) (\(r.status)): \(reason(r)); nothing changed")
                }
                if elapsed >= limit { return .failed("old agent still running (pid \(pid)); nothing changed") }
                sleep(min(tick, limit - elapsed))
            }
        case .rename(let from, let to):
            guard fm.fileExists(atPath: from) else { continue }
            if let why = command(["/bin/mv", "-f", from, to]) { return .failed(why) }
            log("moved \(from) to \(to)")
        case .makeFolder(let path):
            if let why = command(["/bin/mkdir", "-p", path]) { return .failed(why) }
        case .copy(let from, let to):
            // Running the installed copy itself: nothing to swap.
            if URL(fileURLWithPath: from).standardizedFileURL == URL(fileURLWithPath: to).standardizedFileURL { continue }
            // Copied beside the target under a unique name, then renamed over it: the installed binary is never missing.
            let fresh = temporary(to)
            if let why = command(["/bin/cp", from, fresh]) ?? command(["/bin/chmod", "755", fresh]) ?? command(["/bin/mv", "-f", fresh, to]) {
                _ = runner.run(["/bin/rm", "-f", fresh], in: here)
                return .failed(why)
            }
            log("copied the agent to \(to)")
        case .writePlist(let path, let contents):
            let fresh = temporary(path)
            // The text goes as an argument (a plist is a few hundred bytes), so the write is a command the runner sees.
            if let why = command(["/bin/sh", "-c", "printf '%s' \"$1\" > \"$2\"", "sh", contents, fresh]) ?? command(["/bin/mv", "-f", fresh, path]) {
                _ = runner.run(["/bin/rm", "-f", fresh], in: here)
                return .failed(why)
            }
            log("wrote \(path)")
        case .bootstrap(let domain, let plist):
            if let why = launchctl(["bootstrap", domain, plist], name: "bootstrap \(domain)") { return .failed(why) }
            log("bootstrap \(domain) \(plist)")
        case .kickstart(let target):
            if let why = launchctl(["kickstart", "-k", target], name: "kickstart -k \(target)") { return .failed(why) }
            log("kickstart \(target)")
        case .remove(let path):
            if let why = command(["/bin/rm", "-f", path]) { return .failed(why) }
            log("removed \(path)")
        }
    }
    return .done
}
