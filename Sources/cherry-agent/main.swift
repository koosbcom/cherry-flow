// CherryAgent: owns the cards database and serves it on a Unix socket. See specs/step-3b-agent.md.
import CherryCore
import CherryStore
import Foundation
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// Unblocks SIGTERM and SIGINT when a parent spawned us from a thread with them masked (e.g. a Linux libdispatch worker).
func unblockStopSignals() {
    var set = sigset_t()
    sigemptyset(&set)
    sigaddset(&set, SIGTERM)
    sigaddset(&set, SIGINT)
    sigprocmask(SIG_UNBLOCK, &set, nil)
}
unblockStopSignals()

/// Unbuffered, so each line reaches the launchd log at once.
func say(_ text: String) { FileHandle.standardOutput.write(Data((text + "\n").utf8)) }
let home = ProcessInfo.processInfo.environment["HOME"].map { URL(fileURLWithPath: $0) } ?? FileManager.default.homeDirectoryForCurrentUser
let support = home.appendingPathComponent("Library/Application Support/Cherry Flow")
let command = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "help"
let args = Array(CommandLine.arguments.dropFirst(2))

@MainActor func option(_ name: String) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    return args[i + 1]
}
func fail(_ message: String) -> Never { FileHandle.standardError.write(Data((message + "\n").utf8)); exit(1) }
let dbPath = option("--db") ?? support.appendingPathComponent("cherry-flow.sqlite").path
@MainActor func open() -> Store {
    try? FileManager.default.createDirectory(atPath: (dbPath as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    do { return try Store(path: dbPath, credentialIndex: credentialIndexURL(home: home), projectRules: projectRulesURL(home: home), lintBook: lintBookURL(home: home)) } catch { fail("Could not open \(dbPath): \(error)") }
}

switch command {
case "--version", "version":
    say(appVersion)
case "serve":
    let socket = option("--socket") ?? support.appendingPathComponent("agent.sock").path
    let folder = option("--dispatcher") ?? DispatcherFolder.standard(home: home)
    // Off unless passed. The LaunchAgent passes --remote-port 47821 and `tailscale serve` points at http://127.0.0.1:47821.
    if args.contains("--remote-port") && option("--remote-port") == nil { fail("--remote-port takes a port, 0 to 65535 (0: any free port).") }
    let remotePort: Int? = option("--remote-port").map { text in
        guard let n = Int(text), (0...65_535).contains(n) else { fail("--remote-port takes a port, 0 to 65535 (0: any free port).") }
        return n
    }
    // CF-363: one agent per data folder and per socket. A second one leaves the database and the socket file untouched.
    // 75 is EX_TEMPFAIL, so launchd's KeepAlive reads it as "try later", not as a crash.
    func refuse(_ pid: Int32?) -> Never {
        FileHandle.standardError.write(Data("another cherry-agent is running (pid \(pid.map(String.init) ?? "unknown"))\n".utf8))
        exit(75)
    }
    let dataFolder = (dbPath as NSString).deletingLastPathComponent
    do { if case .busy(let pid) = try AgentLock.take(folder: dataFolder) { refuse(pid) } } catch let e as StoreError { fail(e.message) } catch { fail("\(error)") }
    if FileManager.default.fileExists(atPath: socket), AgentServer.answers(socket) { refuse(AgentServer.listenerPID(socket)) }
    let store = open()
    let backups = URL(fileURLWithPath: dataFolder).appendingPathComponent("Backups")
    // How many are kept is Settings ▸ Advanced (settings.json), read at each backup.
    let housekeeping = Housekeeping(store: store, backups: backups, keep: { backupsKept(settings: support.appendingPathComponent("settings.json")) }, start: Date(), log: say)
    let router = Router(store: store, dispatcher: {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: folder).appendingPathComponent("state.json")),
              let cards = try? loadState(data), let readiness = try? loadReadiness(data) else { return nil }
        return DispatcherData(cards: cards, readiness: readiness)
    }, businesses: {
        (try? Data(contentsOf: URL(fileURLWithPath: folder).appendingPathComponent("config.json"))).flatMap(dispatcherBusinesses)
    }, devices: Devices(folder: support), support: support)
    let server: AgentServer
    do { server = try AgentServer(socket: socket, router: router, remotePort: remotePort, log: say) } catch let e as StoreError { fail(e.message) } catch { fail("\(error)") }
    let sessions: AgentSessions
    do { sessions = try startAgentSessions(databasePath: dbPath, log: say) } catch { fail("Could not open agent sessions.") }
    say("CherryAgent on \(socket), database \(dbPath)")
    if let port = server.remotePort { say("CherryAgent remote on 127.0.0.1:\(port)") }
    housekeeping.backUp(now: Date())
    // gh by full path with the agent's own PATH; only whether it is logged in reaches the log. Off the serve loop, so a slow gh never holds up requests.
    let tools = ToolPaths()
    if args.contains("--board-perf") {
        // An invented board does not use the user's GitHub authentication.
    } else if tools.gh == nil { say("gh not found") } else {
        Thread.detachNewThread { say(ghAuthLine(tools, runner: ProcessRunner(environment: tools.childEnvironment()), in: home)) }
    }
    while true {
        withExtendedLifetime(sessions) {
            _ = server.serveOne(waitingAtMost: 60_000)
        }
        housekeeping.tick(now: Date())
    }
case "install", "uninstall":
    // CF-370: a launchd job under dev.cherryflow.agent. --label for manual tests; --migrate-label names an older agent to stop first.
    // An option with no value never falls back to a default: stop before any job is read or changed.
    if let problem = missingValue(args, names: ["--label", "--migrate-label", "--from"]) { fail(problem) }
    let label = option("--label") ?? agentLabel
    guard isLaunchdLabel(label) else { fail("not a launchd label: \(label)") }
    let uid = Int(getuid())
    let runner = ProcessRunner()
    func finish(_ result: InstallResult, _ done: String) -> Never {
        switch result {
        case .done: say(done); exit(0)
        case .failed(let why): fail(why)
        }
    }
    if command == "uninstall" {
        finish(runInstall(uninstallPlan(uid: uid, home: home, label: label), runner: runner, sleep: { Thread.sleep(forTimeInterval: $0) }, log: say),
               "uninstalled \(label); the database and backups are kept")
    }
    // Made absolute here, against the caller's folder, before any job is looked at or stopped.
    let given = option("--from") ?? Bundle.main.executablePath ?? CommandLine.arguments[0]
    guard let from = resolvedAgentBinary(given, cwd: FileManager.default.currentDirectoryPath) else { fail("no agent to install at \(given)") }
    var migrating: MigratingAgent?
    if let old = option("--migrate-label") {
        if let problem = migrationProblem(label: label, migrate: old) { fail(problem) }
        do { migrating = MigratingAgent(label: old, pid: try installedAgent(label: old, uid: uid, home: home, runner: runner)?.pid) }
        catch let e as InstallFailure { fail(e.message) } catch { fail("\(error)") }
    }
    let running: InstalledAgent?
    do { running = try installedAgent(label: label, uid: uid, home: home, runner: runner) } catch let e as InstallFailure { fail(e.message) } catch { fail("\(error)") }
    if let running { say("\(label) is loaded (version \(running.version ?? "unknown")); replacing it with \(appVersion)") }
    let steps = installPlan(uid: uid, home: home, appAgent: from, running: running, label: label, migrating: migrating)
    finish(runInstall(steps, runner: runner, sleep: { Thread.sleep(forTimeInterval: $0) }, log: say), "installed \(label) \(appVersion)")
case "import":
    guard let board = option("--board"), let actions = option("--actions") else { fail("usage: cherry-agent import --board FILE --actions FILE [--db PATH]") }
    do {
        let counts = try open().importBoard(Data(contentsOf: URL(fileURLWithPath: board)), actions: Data(contentsOf: URL(fileURLWithPath: actions)))
        for (list, n) in counts.sorted(by: { $0.key < $1.key }) { say("\(list)\t\(n)") }
        say("total\t\(counts.values.reduce(0, +))")
    } catch let e as StoreError { fail(e.message) } catch { fail("\(error)") }
case "rewrite-state":
    guard let file = args.first else { fail("usage: cherry-agent rewrite-state STATE_JSON [--db PATH]   (writes STATE_JSON.cherry next to it)") }
    do {
        let (data, unknown) = try rewriteState(Data(contentsOf: URL(fileURLWithPath: file)), store: open())
        try data.write(to: URL(fileURLWithPath: file + ".cherry"), options: .atomic)
        say("wrote \(file).cherry")
        for key in unknown { say("no card for \(key), kept as it was") }
    } catch { fail("\(error)") }
case "rewrite-ids":
    // The app's own files: deliverables, notified, conversations, answers, following. Each is rewritten in place, with a .trello copy kept.
    let files = args.filter { !$0.hasPrefix("--") && $0 != option("--db") }
    let back = args.contains("--to-trello")
    guard !files.isEmpty else { fail("usage: cherry-agent rewrite-ids FILE... [--to-trello] [--db PATH]") }
    let store = open()
    for file in files {
        let url = URL(fileURLWithPath: file)
        guard let data = try? Data(contentsOf: url) else { say("\(file): not there, skipped"); continue }
        do {
            let (out, changed) = try rewriteIDs(data, store: store, toTrello: back)
            if changed > 0 {
                try data.write(to: URL(fileURLWithPath: file + (back ? ".cherry" : ".trello")), options: .atomic)
                try out.write(to: url, options: .atomic)
            }
            say("\(url.lastPathComponent): \(changed) ids moved to \(back ? "Trello" : "CF") ids")
        } catch { fail("\(file): \(error)") }
    }
case "device":
    // The iPads that may reach the agent. The token is printed once, by add; list never shows one.
    let devices = Devices(folder: support)
    let sub = args.first ?? "", name = args.dropFirst().joined(separator: " ")
    do {
        switch sub {
        case "add" where !name.isEmpty:
            let token = try devices.add(name: name)
            say("Token for \(name), shown only now:")
            say(token)
        case "list":
            let iso = ISO8601DateFormatter()
            for d in try devices.list() { say("\(d.name)\tadded \(iso.string(from: d.created))\tlast seen \(d.lastSeen.map(iso.string) ?? "never")") }
        case "remove" where !name.isEmpty:
            try devices.remove(name: name)
            say("removed \(name)")
        default: fail("usage: cherry-agent device add NAME | device list | device remove NAME")
        }
    } catch let e as StoreError { fail(e.message) } catch { fail("\(error)") }
case "changes":
    guard let since = option("--since").flatMap(isoDate) else { fail("usage: cherry-agent changes --since 2026-12-10T21:00:00Z [--db PATH]") }
    do { for c in try open().changes(since: since) { say("\(c.at)\t\(c.card)\t\(c.kind)\t\(c.author)\t\(c.detail.replacingOccurrences(of: "\n", with: " ⏎ "))") } }
    catch { fail("\(error)") }
default:
    say("""
    cherry-agent --version
    cherry-agent install [--from AGENT_BINARY] [--label LABEL] [--migrate-label OLD_LABEL]
    cherry-agent uninstall [--label LABEL]
    cherry-agent serve [--db PATH] [--socket PATH] [--dispatcher FOLDER] [--remote-port N]
    cherry-agent import --board FILE --actions FILE [--db PATH]
    cherry-agent rewrite-state STATE_JSON [--db PATH]
    cherry-agent rewrite-ids FILE... [--to-trello] [--db PATH]
    cherry-agent changes --since ISO_DATE [--db PATH]
    cherry-agent device add NAME | device list | device remove NAME
    """)
}
