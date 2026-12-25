import Foundation
import Testing
@testable import CherryCore

/// Records every command. launchctl and kill never run for real: `answer` decides them, by default "not loaded" and "gone".
/// File commands (mkdir, cp, chmod, mv, rm) really run, inside the test's temporary home.
private final class FakeRunner: CommandRunner, @unchecked Sendable {
    var commands: [[String]] = []
    var answer: ([String]) -> CommandResult?
    init(_ answer: @escaping ([String]) -> CommandResult? = { _ in nil }) { self.answer = answer }
    func run(_ args: [String], in dir: URL) -> CommandResult {
        commands.append(args)
        if let a = answer(args) { return a }
        if args.starts(with: ["/bin/launchctl", "print"]) { return notLoaded }
        if args.first == "/bin/launchctl" { return ok }
        if args.first == "/bin/kill" { return gone }
        return ProcessRunner().run(args, in: dir)
    }
    var launchctl: [[String]] { commands.filter { $0.first == "/bin/launchctl" && $0[1] != "print" } }
}
private let ok = CommandResult(status: 0, out: "", err: "")
private let gone = CommandResult(status: 1, out: "", err: "kill: 4242: No such process")
private let notLoaded = CommandResult(status: 113, out: "", err: "Could not find service \"x\" in domain for user gui: 501")
private let loaded = CommandResult(status: 0, out: "gui/501/x = {\n\tstate = running\n}\n", err: "")

private let home = URL(fileURLWithPath: "/Users/someone")
private let appAgent = "/Applications/Cherry Flow.app/Contents/MacOS/cherry-agent"
private let copy = "/Users/someone/Library/Application Support/Cherry Flow/bin/cherry-agent"
private let plist = "/Users/someone/Library/LaunchAgents/dev.cherryflow.agent.plist"
private let logs = "/Users/someone/Library/Logs/Cherry Flow"

private let expectedPlist = """
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
\t<key>Label</key>
\t<string>dev.cherryflow.agent</string>
\t<key>Program</key>
\t<string>/Users/someone/Library/Application Support/Cherry Flow/bin/cherry-agent</string>
\t<key>ProgramArguments</key>
\t<array>
\t\t<string>/Users/someone/Library/Application Support/Cherry Flow/bin/cherry-agent</string>
\t\t<string>serve</string>
\t\t<string>--remote-port</string>
\t\t<string>47821</string>
\t</array>
\t<key>KeepAlive</key>
\t<true/>
\t<key>RunAtLoad</key>
\t<true/>
\t<key>EnvironmentVariables</key>
\t<dict>
\t\t<key>PATH</key>
\t\t<string>/Users/someone/Library/Application Support/Cherry Flow/tools/bin:/Users/someone/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin</string>
\t</dict>
\t<key>StandardOutPath</key>
\t<string>/Users/someone/Library/Logs/Cherry Flow/agent.log</string>
\t<key>StandardErrorPath</key>
\t<string>/Users/someone/Library/Logs/Cherry Flow/agent.log</string>
</dict>
</plist>

"""

/// The steps every install ends with.
private let freshSteps: [InstallStep] = [
    .makeFolder("/Users/someone/Library/Application Support/Cherry Flow/bin"),
    .copy(from: appAgent, to: copy),
    .makeFolder("/Users/someone/Library/LaunchAgents"),
    .makeFolder(logs),
    .writePlist(path: plist, contents: expectedPlist),
    .bootstrap(domain: "gui/501", plist: plist),
    .kickstart("gui/501/dev.cherryflow.agent"),
]

/// A home under the temporary folder, with the app's agent and, if asked, an old LaunchAgent.
private func tempHome(oldLabel: String? = nil) throws -> (home: URL, app: URL) {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("agent-install-\(UUID().uuidString)")
    let h = root.appendingPathComponent("home")
    let app = root.appendingPathComponent("Cherry Flow.app/Contents/MacOS/cherry-agent")
    try FileManager.default.createDirectory(at: app.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("#!/bin/sh\necho 9.9.9\n".utf8).write(to: app)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: app.path)
    if let oldLabel {
        let agents = h.appendingPathComponent("Library/LaunchAgents")
        try FileManager.default.createDirectory(at: agents, withIntermediateDirectories: true)
        try Data("<plist/>".utf8).write(to: agents.appendingPathComponent("\(oldLabel).plist"))
    }
    return (h, app)
}

@Suite struct AgentInstallTests {
    @Test("T30 fresh install and update plans")
    func freshAndUpdate() {
        // Nothing loaded: copy, plist, bootstrap, kickstart.
        let fresh = installPlan(uid: 501, home: home, appAgent: appAgent, running: nil)
        #expect(fresh == freshSteps)
        #expect(agentPlist(label: agentLabel, program: copy, logs: logs, home: home.path) == expectedPlist)

        // Another version loaded: bootout and wait for it first, then the same steps.
        let old = InstalledAgent(pid: 700, version: "0.0.9")
        let update = installPlan(uid: 501, home: home, appAgent: appAgent, running: old)
        #expect(update == [.bootout("gui/501/dev.cherryflow.agent"), .waitGone(pid: 700, seconds: 10)] + freshSteps)

        // Loaded but not running (KeepAlive between restarts): bootout only.
        let idle = installPlan(uid: 501, home: home, appAgent: appAgent, running: InstalledAgent(pid: nil, version: nil))
        #expect(idle == [.bootout("gui/501/dev.cherryflow.agent")] + freshSteps)

        // A label of its own for manual tests changes the plist and the service names, nothing else.
        let own = installPlan(uid: 501, home: home, appAgent: appAgent, running: nil, label: "dev.cherryflow.agent.test")
        let ownPlist = "/Users/someone/Library/LaunchAgents/dev.cherryflow.agent.test.plist"
        #expect(own.contains(.bootstrap(domain: "gui/501", plist: ownPlist)))
        #expect(own.contains(.kickstart("gui/501/dev.cherryflow.agent.test")))
        #expect(own.contains(.writePlist(path: ownPlist, contents: agentPlist(label: "dev.cherryflow.agent.test", program: copy, logs: logs, home: home.path))))
    }

    @Test("T30 the plist escapes XML in paths")
    func plistEscapes() {
        let text = agentPlist(label: "a&b", program: "/x/<y>", logs: "/l", home: "/h")
        #expect(text.contains("<string>a&amp;b</string>"))
        #expect(text.contains("<string>/x/&lt;y&gt;</string>"))
    }

    @Test("T30 reading what launchctl print says")
    func readsLaunchctlPrint() throws {
        let r = FakeRunner { args in
            if args.starts(with: ["/bin/launchctl", "print"]) { return CommandResult(status: 0, out: "gui/501/dev.cherryflow.agent = {\n\tstate = running\n\tpid = 812\n}\n", err: "") }
            return CommandResult(status: 0, out: "0.0.9\n", err: "")
        }
        #expect(try installedAgent(label: agentLabel, uid: 501, home: home, runner: r) == InstalledAgent(pid: 812, version: "0.0.9"))
        #expect(r.commands.first == ["/bin/launchctl", "print", "gui/501/dev.cherryflow.agent"])
        #expect(try installedAgent(label: agentLabel, uid: 501, home: home, runner: FakeRunner { _ in notLoaded }) == nil)
        // F2: a print that fails for another reason is not "nothing loaded".
        #expect(throws: InstallFailure.self) {
            try installedAgent(label: agentLabel, uid: 501, home: home, runner: FakeRunner { _ in CommandResult(status: 5, out: "", err: "Input/output error") })
        }
    }

    @Test("T30 the steps run through the runner and the files land in the home")
    func runsFresh() throws {
        let (h, app) = try tempHome()
        defer { try? FileManager.default.removeItem(at: h.deletingLastPathComponent()) }
        let r = FakeRunner()
        let steps = installPlan(uid: 501, home: h, appAgent: app.path, running: nil)
        #expect(runInstall(steps, runner: r, sleep: { _ in }) == .done)
        let copied = h.appendingPathComponent("Library/Application Support/Cherry Flow/bin/cherry-agent")
        #expect(FileManager.default.isExecutableFile(atPath: copied.path))
        #expect(try Data(contentsOf: copied) == Data(contentsOf: app))
        let written = try String(contentsOf: h.appendingPathComponent("Library/LaunchAgents/dev.cherryflow.agent.plist"), encoding: .utf8)
        #expect(written == agentPlist(label: agentLabel, program: copied.path, logs: h.appendingPathComponent("Library/Logs/Cherry Flow").path, home: h.path))
        #expect(r.launchctl == [["/bin/launchctl", "bootstrap", "gui/501", h.appendingPathComponent("Library/LaunchAgents/dev.cherryflow.agent.plist").path],
                                ["/bin/launchctl", "kickstart", "-k", "gui/501/dev.cherryflow.agent"]])

        // Again on top of the loaded agent: bootout first, the copy is replaced, no error.
        // F6: the new build has other bytes; the installed copy is that build, and no temporary copy is left behind.
        try Data("#!/bin/sh\necho 9.9.10\n".utf8).write(to: app)
        let again = installPlan(uid: 501, home: h, appAgent: app.path, running: InstalledAgent(pid: nil, version: "0.0.9"))
        #expect(runInstall(again, runner: r, sleep: { _ in }) == .done)
        #expect(r.launchctl.suffix(3).map { $0[1] } == ["bootout", "bootstrap", "kickstart"])
        #expect(try Data(contentsOf: copied) == Data("#!/bin/sh\necho 9.9.10\n".utf8))
        #expect(FileManager.default.isExecutableFile(atPath: copied.path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: copied.deletingLastPathComponent().path) == ["cherry-agent"])
        let cps = r.commands.filter { $0.first == "/bin/cp" }
        #expect(cps.count == 2 && cps[0].last != cps[1].last && cps.allSatisfy { $0.last != copied.path })
    }

    @Test("T30 a failed bootstrap stops before kickstart")
    func bootstrapFails() throws {
        let (h, app) = try tempHome()
        defer { try? FileManager.default.removeItem(at: h.deletingLastPathComponent()) }
        let r = FakeRunner { $0.starts(with: ["/bin/launchctl", "bootstrap"]) ? CommandResult(status: 5, out: "", err: "Bootstrap failed: 5: Input/output error") : nil }
        let result = runInstall(installPlan(uid: 501, home: h, appAgent: app.path, running: nil), runner: r, sleep: { _ in })
        #expect(result == .failed("launchctl bootstrap gui/501 failed (5): Bootstrap failed: 5: Input/output error"))
        #expect(!r.commands.contains { $0.contains("kickstart") })
    }

    @Test("T31 migrates the old label without overlap")
    func migrates() throws {
        // The plan: the old one is stopped and gone before anything new is loaded.
        let plan = installPlan(uid: 501, home: home, appAgent: appAgent, running: nil,
                               migrating: MigratingAgent(label: "org.example.old", pid: 4242))
        let oldPlist = "/Users/someone/Library/LaunchAgents/org.example.old.plist"
        #expect(plan == [.bootout("gui/501/org.example.old"), .waitGone(pid: 4242, seconds: 10),
                         .rename(from: oldPlist, to: oldPlist + ".migrated")] + freshSteps)

        // The old process exits 2 s after the bootout.
        let (h, app) = try tempHome(oldLabel: "org.example.old")
        defer { try? FileManager.default.removeItem(at: h.deletingLastPathComponent()) }
        var clock = 0.0
        let agents = h.appendingPathComponent("Library/LaunchAgents")
        func there(_ name: String) -> Bool { FileManager.default.fileExists(atPath: agents.appendingPathComponent(name).path) }
        var atBootstrap: [Bool] = []
        let r = FakeRunner { args in
            if args.first == "/bin/kill" { return clock < 2 ? ok : gone }
            if args.starts(with: ["/bin/launchctl", "bootstrap"]) {
                atBootstrap = [there("org.example.old.plist"), there("org.example.old.plist.migrated"), there("dev.cherryflow.agent.plist"),
                               FileManager.default.fileExists(atPath: installedAgentPath(home: h))]
            }
            return nil
        }
        let steps = installPlan(uid: 501, home: h, appAgent: app.path, running: nil, migrating: MigratingAgent(label: "org.example.old", pid: 4242))
        #expect(runInstall(steps, runner: r, sleep: { clock += $0 }, now: { clock }) == .done)
        #expect(clock >= 2 && clock < 3)
        // F5: when bootstrap runs, the old plist is already set aside and the new plist and binary are in place.
        #expect(atBootstrap == [false, true, true, true])
        let verbs = r.commands.map { $0.first == "/bin/launchctl" ? $0[1] : ($0.first! as NSString).lastPathComponent }
        #expect(verbs.first == "bootout")
        // The whole order: stop the old one, see it gone, set its plist aside, copy, write, load.
        #expect(verbs == ["bootout", "print"] + Array(repeating: "kill", count: 5) + ["mv", "mkdir", "cp", "chmod", "mv", "mkdir", "mkdir", "sh", "mv", "bootstrap", "kickstart"])
        #expect(r.commands.first == ["/bin/launchctl", "bootout", "gui/501/org.example.old"])
        #expect(Array(verbs.drop { $0 != "bootstrap" }) == ["bootstrap", "kickstart"])
        #expect(verbs.lastIndex(of: "kill")! < verbs.firstIndex(of: "bootstrap")!)
        #expect(r.commands.contains(["/bin/kill", "-0", "4242"]))
        #expect(!FileManager.default.fileExists(atPath: agents.appendingPathComponent("org.example.old.plist").path))
        #expect(FileManager.default.fileExists(atPath: agents.appendingPathComponent("org.example.old.plist.migrated").path))
        #expect(FileManager.default.fileExists(atPath: agents.appendingPathComponent("dev.cherryflow.agent.plist").path))
    }

    @Test("T31 the old agent still alive at 10 s: nothing new is loaded")
    func migrationAborts() throws {
        let (h, app) = try tempHome(oldLabel: "org.example.old")
        defer { try? FileManager.default.removeItem(at: h.deletingLastPathComponent()) }
        var clock = 0.0
        let r = FakeRunner { $0.first == "/bin/kill" ? ok : nil }
        let steps = installPlan(uid: 501, home: h, appAgent: app.path, running: nil, migrating: MigratingAgent(label: "org.example.old", pid: 4242))
        #expect(runInstall(steps, runner: r, sleep: { clock += $0 }, now: { clock }) == .failed("old agent still running (pid 4242); nothing changed"))
        #expect(clock >= 10 && clock < 11)
        #expect(!r.commands.contains { $0.contains("bootstrap") || $0.contains("kickstart") })
        let agents = h.appendingPathComponent("Library/LaunchAgents")
        #expect(FileManager.default.fileExists(atPath: agents.appendingPathComponent("org.example.old.plist").path))
        #expect(!FileManager.default.fileExists(atPath: agents.appendingPathComponent("org.example.old.plist.migrated").path))
        #expect(!FileManager.default.fileExists(atPath: agents.appendingPathComponent("dev.cherryflow.agent.plist").path))
        #expect(!FileManager.default.fileExists(atPath: h.appendingPathComponent("Library/Application Support/Cherry Flow/bin").path))
    }

    @Test("T31 the 10 s limit counts slow probes too")
    func slowProbe() throws {
        // F3: each kill -0 takes 3 s. The deadline is on the clock, not on the sleeps.
        var clock = 0.0
        let r = FakeRunner { args in if args.first == "/bin/kill" { clock += 3; return ok }; return nil }
        let result = runInstall([.waitGone(pid: 4242, seconds: 10), .bootstrap(domain: "gui/501", plist: "/nowhere.plist")],
                                runner: r, sleep: { clock += $0 }, now: { clock })
        #expect(result == .failed("old agent still running (pid 4242); nothing changed"))
        #expect(clock >= 10 && clock < 11)
        #expect(r.commands.filter { $0.first == "/bin/kill" }.count == 3)
        #expect(r.launchctl.isEmpty)
    }

    @Test("T31 a gone answer that arrives after the 10 s limit still aborts")
    func goneAfterDeadline() {
        // F3 round 2: alive until 9.5 s; the probe started at 9.5 s takes 0.75 s and says gone at 10.25 s. Too late: abort.
        var clock = 0.0
        let r = FakeRunner { args in
            guard args.first == "/bin/kill" else { return nil }
            if clock >= 9.5 { clock += 0.75; return gone }
            return ok
        }
        let result = runInstall([.waitGone(pid: 4242, seconds: 10), .bootstrap(domain: "gui/501", plist: "/nowhere.plist")],
                                runner: r, sleep: { clock += $0 }, now: { clock })
        #expect(result == .failed("old agent still running (pid 4242); nothing changed"))
        #expect(r.launchctl.isEmpty)
    }

    @Test("T31 the last sleep never runs past the limit")
    func sleepCappedAtDeadline() {
        // F3 round 2: probes take 0.3 s; the sleep before the last probe is cut to what is left, so the abort lands at 10 s, not after.
        var clock = 0.0
        var sleeps: [Double] = []
        let r = FakeRunner { args in if args.first == "/bin/kill" { clock += 0.3; return ok }; return nil }
        let result = runInstall([.waitGone(pid: 4242, seconds: 10)], runner: r, sleep: { sleeps.append($0); clock += $0 }, now: { clock })
        #expect(result == .failed("old agent still running (pid 4242); nothing changed"))
        #expect(sleeps.allSatisfy { $0 > 0 && $0 <= 0.5 })
        #expect(clock <= 10.3 + 1e-9)
    }

    @Test("T31 a probe error is not a gone pid")
    func probeError() {
        // F3: only "No such process" means the pid is gone.
        let r = FakeRunner { $0.first == "/bin/kill" ? CommandResult(status: 1, out: "", err: "kill: 4242: Operation not permitted") : nil }
        let result = runInstall([.waitGone(pid: 4242, seconds: 10), .bootstrap(domain: "gui/501", plist: "/nowhere.plist")],
                                runner: r, sleep: { _ in }, now: { 0 })
        #expect(result == .failed("could not check pid 4242 (1): kill: 4242: Operation not permitted; nothing changed"))
        #expect(r.launchctl.isEmpty)
    }

    @Test("T31 a bootout that leaves the job loaded stops the run")
    func bootoutFails() throws {
        // F2: bootout fails and launchctl still lists the old job: no rename, no bootstrap.
        let (h, app) = try tempHome(oldLabel: "org.example.old")
        defer { try? FileManager.default.removeItem(at: h.deletingLastPathComponent()) }
        var clock = 0.0
        let r = FakeRunner { args in
            if args.starts(with: ["/bin/launchctl", "bootout"]) { return CommandResult(status: 5, out: "", err: "Boot-out failed: 5: Input/output error") }
            if args.starts(with: ["/bin/launchctl", "print"]) { return loaded }
            return nil
        }
        let steps = installPlan(uid: 501, home: h, appAgent: app.path, running: nil, migrating: MigratingAgent(label: "org.example.old", pid: 4242))
        #expect(runInstall(steps, runner: r, sleep: { clock += $0 }, now: { clock }) ==
                .failed("launchctl bootout gui/501/org.example.old failed (5): Boot-out failed: 5: Input/output error; nothing changed"))
        #expect(r.launchctl.map { $0[1] } == ["bootout"])
        #expect(FileManager.default.fileExists(atPath: h.appendingPathComponent("Library/LaunchAgents/org.example.old.plist").path))

        // A bootout that answers 0 but leaves the job loaded for 10 s stops the run too.
        clock = 0
        let slow = FakeRunner { $0.starts(with: ["/bin/launchctl", "print"]) ? loaded : nil }
        #expect(runInstall(steps, runner: slow, sleep: { clock += $0 }, now: { clock }) ==
                .failed("gui/501/org.example.old is still loaded after bootout; nothing changed"))
        #expect(clock >= 10 && clock < 11)
        #expect(slow.launchctl.map { $0[1] } == ["bootout"])

        // A bootout that fails because nothing was loaded is fine.
        let absent = FakeRunner { $0.starts(with: ["/bin/launchctl", "bootout"]) ? CommandResult(status: 3, out: "", err: "Boot-out failed: 3: No such process") : nil }
        #expect(runInstall([.bootout("gui/501/org.example.old")], runner: absent, sleep: { _ in }, now: { 0 }) == .done)
    }

    @Test("T30 writing the plist goes through the runner, and its failure stops the run")
    func plistWriteThroughRunner() throws {
        // F5 round 2: the plist text is written by a command the runner sees; a failure there means no bootstrap.
        let (h, app) = try tempHome()
        defer { try? FileManager.default.removeItem(at: h.deletingLastPathComponent()) }
        let plistPath = launchAgentPlist(label: agentLabel, home: h)
        let r = FakeRunner { args in
            args.first == "/bin/sh" && args.contains(where: { $0.hasPrefix(plistPath + ".") }) ? CommandResult(status: 1, out: "", err: "disk full") : nil
        }
        let result = runInstall(installPlan(uid: 501, home: h, appAgent: app.path, running: nil), runner: r, sleep: { _ in }, now: { 0 })
        guard case .failed(let why) = result else { Issue.record("expected a failure"); return }
        #expect(why.hasSuffix("disk full"))
        #expect(r.launchctl.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: plistPath))
        // The write command carries the exact plist text.
        let write = try #require(r.commands.first { $0.first == "/bin/sh" })
        #expect(write.contains(agentPlist(label: agentLabel, program: installedAgentPath(home: h), logs: h.appendingPathComponent("Library/Logs/Cherry Flow").path, home: h.path)))
    }

    @Test("T30 a relative or missing agent binary is refused before any job is stopped")
    func agentSourceChecked() throws {
        // F7: the path is made absolute against the caller's folder before anything runs.
        let (h, app) = try tempHome()
        defer { try? FileManager.default.removeItem(at: h.deletingLastPathComponent()) }
        let folder = app.deletingLastPathComponent().path
        #expect(resolvedAgentBinary("./cherry-agent", cwd: folder) == app.resolvingSymlinksInPath().path)
        #expect(resolvedAgentBinary("cherry-agent", cwd: folder) == app.resolvingSymlinksInPath().path)
        #expect(resolvedAgentBinary(app.path, cwd: "/") == app.resolvingSymlinksInPath().path)
        #expect(resolvedAgentBinary("./missing", cwd: folder) == nil)
        #expect(resolvedAgentBinary(folder, cwd: "/") == nil)

        // runInstall itself refuses a copy from a relative or missing path, before the bootout.
        for from in ["./cherry-agent", h.appendingPathComponent("missing").path] {
            let r = FakeRunner()
            let steps = installPlan(uid: 501, home: h, appAgent: from, running: InstalledAgent(pid: 700, version: "0.0.9"))
            #expect(runInstall(steps, runner: r, sleep: { _ in }, now: { 0 }) == .failed("no agent binary at \(from); nothing changed"))
            #expect(r.commands.isEmpty)
        }
    }

    @Test("T31 an option without a value is refused")
    func optionsNeedValues() {
        // F4: before anything is read or changed.
        let names = ["--label", "--migrate-label", "--from"]
        #expect(missingValue(["--label"], names: names) == "--label needs a value")
        #expect(missingValue(["--migrate-label", "--label", "x"], names: names) == "--migrate-label needs a value")
        #expect(missingValue(["--label", ""], names: names) == "--label needs a value")
        #expect(missingValue(["--label", "dev.cherryflow.agent.test", "--migrate-label", "org.example.old"], names: names) == nil)
        #expect(missingValue([], names: names) == nil)
    }

    @Test("T31 migrating to the same label is refused")
    func sameLabel() {
        #expect(migrationProblem(label: agentLabel, migrate: agentLabel) != nil)
        #expect(migrationProblem(label: agentLabel, migrate: "org.example.old") == nil)
        #expect(migrationProblem(label: agentLabel, migrate: "../evil") != nil)
    }

    @Test("T32 uninstall keeps data")
    func uninstallKeepsData() throws {
        let plan = uninstallPlan(uid: 501, home: home)
        #expect(plan == [.bootout("gui/501/dev.cherryflow.agent"), .remove(plist)])
        let support = "/Users/someone/Library/Application Support/Cherry Flow"
        #expect(!plan.contains { $0.paths.contains { $0.hasPrefix(support) } })

        // Run against a temp home that has a database and backups: they stay.
        let (h, _) = try tempHome(oldLabel: agentLabel)
        defer { try? FileManager.default.removeItem(at: h.deletingLastPathComponent()) }
        let data = h.appendingPathComponent("Library/Application Support/Cherry Flow")
        try FileManager.default.createDirectory(at: data.appendingPathComponent("Backups"), withIntermediateDirectories: true)
        try Data("db".utf8).write(to: data.appendingPathComponent("cherry-flow.sqlite"))
        try Data("b".utf8).write(to: data.appendingPathComponent("Backups/one.sqlite"))
        let r = FakeRunner()
        #expect(runInstall(uninstallPlan(uid: 501, home: h), runner: r, sleep: { _ in }) == .done)
        #expect(r.launchctl == [["/bin/launchctl", "bootout", "gui/501/dev.cherryflow.agent"]])
        #expect(!FileManager.default.fileExists(atPath: h.appendingPathComponent("Library/LaunchAgents/dev.cherryflow.agent.plist").path))
        #expect(FileManager.default.fileExists(atPath: data.appendingPathComponent("cherry-flow.sqlite").path))
        #expect(FileManager.default.fileExists(atPath: data.appendingPathComponent("Backups/one.sqlite").path))

        // F2: the job is still loaded after bootout: the plist stays and the run says so.
        let plistFile = h.appendingPathComponent("Library/LaunchAgents/dev.cherryflow.agent.plist")
        try Data("<plist/>".utf8).write(to: plistFile)
        var clock = 0.0
        let stuck = FakeRunner { $0.starts(with: ["/bin/launchctl", "print"]) ? loaded : nil }
        #expect(runInstall(uninstallPlan(uid: 501, home: h), runner: stuck, sleep: { clock += $0 }, now: { clock }) ==
                .failed("gui/501/dev.cherryflow.agent is still loaded after bootout; nothing changed"))
        #expect(FileManager.default.fileExists(atPath: plistFile.path))
    }
}
