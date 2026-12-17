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
let command = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "help"
let args = Array(CommandLine.arguments.dropFirst(2))

@MainActor func option(_ name: String) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    return args[i + 1]
}
// --data: another support folder (tests); dispatcher.json, the database and the socket default to it.
let support = option("--data").map { URL(fileURLWithPath: $0) } ?? cherryDataFolder(home: home)
func fail(_ message: String) -> Never { FileHandle.standardError.write(Data((message + "\n").utf8)); exit(1) }
let dbPath = option("--db") ?? support.appendingPathComponent("cherry-flow.sqlite").path
@MainActor func open() -> Store {
    try? FileManager.default.createDirectory(atPath: (dbPath as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    do { return try Store(path: dbPath, credentialIndex: credentialIndexURL(home: home)) } catch { fail("Could not open \(dbPath): \(error)") }
}

/// CF-383: T3 on this Mac for the dispatcher, from T3's server-runtime.json and the token the app saved in the login keychain
/// (CherryKeychain: service Cherry Flow, account t3-token). The token is read once it is first needed and kept; the runtime file each time, since
/// T3's port can change.
final class AgentT3: @unchecked Sendable {
    let home: URL
    private let lock = NSLock()
    private var saved: String?
    init(home: URL) { self.home = home }
    var token: String? { lock.withLock { saved } }

    struct Missing: Error, CustomStringConvertible { let description: String }

    func client() throws -> any T3Threads {
        let t3Home = home.appendingPathComponent(".t3")
        guard let runtime = ["userdata", "dev"].lazy.compactMap({ FileManager.default.contents(atPath: t3Home.appendingPathComponent("\($0)/server-runtime.json").path) }).first else {
            throw Missing(description: "T3 is not running (no server-runtime.json)")
        }
        let token: String = try lock.withLock {
            if let saved { return saved }
            let r = ProcessRunner().run(["/usr/bin/security", "find-generic-password", "-s", CherryKeychain.service, "-a", CherryKeychain.t3Account, "-w"], in: home)
            let value = r.out.trimmingCharacters(in: .whitespacesAndNewlines)
            guard r.status == 0, !value.isEmpty else { throw Missing(description: "no T3 token; connect T3 in Settings") }
            saved = value
            return value
        }
        return try T3Client.local(runtimeJSON: runtime, token: token)
    }
}

/// CF-386: --dispatcher names a Node dispatcher folder whose state.json the routes read while Node still runs. No default.
@MainActor func dispatcherOption() -> String? { option("--dispatcher") }

switch command {
case "--version", "version":
    say(appVersion)
case "paths":
    // CF-386: the folders `serve` would use with the same options. Reads and makes nothing.
    say("data \(support.path)")
    say("database \(dbPath)")
    say("socket \(option("--socket") ?? support.appendingPathComponent("agent.sock").path)")
    say("dispatcher \(dispatcherOption() ?? "none")")
case "serve":
    let socket = option("--socket") ?? support.appendingPathComponent("agent.sock").path
    let folder = dispatcherOption()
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
    // The dispatcher's state: the Node folder's state.json when --dispatcher names one, else the agent's own database.
    let ownState = SQLiteStateStore(store: store)
    let router = Router(store: store, dispatcher: {
        let saved = folder.map { try? Data(contentsOf: URL(fileURLWithPath: $0).appendingPathComponent("state.json")) } ?? (try? ownState.load())
        guard let data = saved ?? (folder == nil ? Data(#"{"cards":{}}"#.utf8) : nil),
              let cards = try? loadState(data), let readiness = try? loadReadiness(data) else { return nil }
        return DispatcherData(cards: cards, readiness: readiness)
    }, businesses: {
        folder.flatMap { try? Data(contentsOf: URL(fileURLWithPath: $0).appendingPathComponent("config.json")) }.flatMap(dispatcherBusinesses)
    }, devices: Devices(folder: support), support: support,
       slots: Slots(config: support.appendingPathComponent("dispatcher.json"), log: say))
    let server: AgentServer
    do { server = try AgentServer(socket: socket, router: router, remotePort: remotePort, log: say) } catch let e as StoreError { fail(e.message) } catch { fail("\(error)") }
    say("CherryAgent on \(socket), database \(dbPath)")
    if let port = server.remotePort { say("CherryAgent remote on 127.0.0.1:\(port)") }
    housekeeping.backUp(now: Date())
    // gh by full path with the agent's own PATH; only whether it is logged in reaches the log. Off the serve loop, so a slow gh never holds up requests.
    let tools = ToolPaths()
    if tools.gh == nil { say("gh not found") } else {
        Thread.detachNewThread { say(ghAuthLine(tools, runner: ProcessRunner(environment: tools.childEnvironment()), in: home)) }
    }
    // CF-383: the Swift dispatcher, in the mode dispatcher.json names (off until it says otherwise), read again every tick.
    // Its events go to events.jsonl or shadow-events.jsonl in the data folder.
    let agentT3 = AgentT3(home: home)
    let dispatcherLoop = DispatcherLoop(
        configURL: support.appendingPathComponent("dispatcher.json"), dataFolder: support,
        board: DispatcherBoardStore(store: store), state: MirroredState(ownState, mirror: support.appendingPathComponent("state.json")),
        t3: { try agentT3.client() }, runner: ProcessRunner(environment: tools.childEnvironment()), tools: DispatcherTools(tools),
        prompts: DispatcherPromptBook(overridesDir: support.appendingPathComponent("prompts")),
        secrets: { DispatcherEngine.secrets(environment: ProcessInfo.processInfo.environment, extra: agentT3.token.map { [$0] } ?? []) },
        log: say)
    Task.detached { await dispatcherLoop.run() }
    while true {
        server.serveOne(waitingAtMost: 60_000)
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
case "import-state":
    // CF-369: the Node state.json into the agent's SQLite. Only the database's owner writes it: the running agent, through
    // its socket, or this command once it holds agent.lock. Lock held and no answer: 75 (EX_TEMPFAIL), nothing touched.
    let values = [option("--db"), option("--socket")].compactMap { $0 }
    guard let file = args.first(where: { !$0.hasPrefix("--") && !values.contains($0) }) else { fail("usage: cherry-agent import-state STATE_JSON [--db PATH] [--socket PATH]") }
    guard let data = FileManager.default.contents(atPath: file) else { fail("Could not read \(file)") }
    let socket = option("--socket") ?? support.appendingPathComponent("agent.sock").path
    func report(_ imported: Int, _ unknown: [String]) {
        say("imported \(imported), unknown \(unknown.count)")
        for key in unknown { say("no card for \(key), not imported") }
    }
    if AgentServer.answers(socket) {
        guard let reply = agentHTTP(socket: socket, method: "POST", target: "/agent/dispatcher/import-state", headers: ["Content-Type": "application/json"], body: data, timeout: 120) else {
            fail("The agent on \(socket) did not reply; run import-state again.")
        }
        let body = (try? JSONSerialization.jsonObject(with: reply.data)) as? [String: Any] ?? [:]
        guard reply.status == 200 else { fail(body["error"] as? String ?? "The agent refused the import (HTTP \(reply.status)).") }
        report(body["imported"] as? Int ?? 0, body["unknownCards"] as? [String] ?? [])
    } else {
        let dataFolder = (dbPath as NSString).deletingLastPathComponent
        let lock: AgentLock
        do {
            switch try AgentLock.take(folder: dataFolder) {
            case .held(let held): lock = held
            case .busy(let pid):
                FileHandle.standardError.write(Data("agent.lock is held (pid \(pid.map(String.init) ?? "unknown")) and no agent answers on \(socket); nothing imported. Try again in a moment.\n".utf8))
                exit(75)
            }
        } catch let e as StoreError { fail(e.message) } catch { fail("\(error)") }
        do {
            let done = try open().importDispatcherState(data)
            report(done.imported, done.unknown)
        } catch let e as StoreError { fail(e.message) } catch { fail("\(error)") }
        withExtendedLifetime(lock) {}
    }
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
case "shadow-compare":
    // Node's events.jsonl against the Swift shadow's; exit 1 when a divergence has no explanation (CF-364).
    let usage = "usage: cherry-agent shadow-compare --node EVENTS_JSONL --swift SHADOW_EVENTS_JSONL [--known FILE] [--since ISO_DATE]"
    // An option given with no value is an error, never a silent default.
    for name in ["--node", "--swift", "--known", "--since"] where args.contains(name) {
        guard let value = option(name), !value.hasPrefix("--") else { fail("\(name) needs a value.\n\(usage)") }
    }
    guard let nodePath = option("--node"), let swiftPath = option("--swift") else { fail(usage) }
    guard let node = FileManager.default.contents(atPath: nodePath) else { fail("Could not read \(nodePath)") }
    guard let shadow = FileManager.default.contents(atPath: swiftPath) else { fail("Could not read \(swiftPath)") }
    var known = ""
    if let path = option("--known") {
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { fail("Could not read \(path)") }
        known = text
    }
    var since: Date?
    if let text = option("--since") {
        guard let date = shadowDate(text) else { fail("--since takes an ISO 8601 date, such as 2026-12-17T00:00:00Z or 2026-12-17T00:00:00-03:00.") }
        since = date
    }
    let report = compareShadow(node: node, swift: shadow, known: known, since: since, now: Date())
    FileHandle.standardOutput.write(Data(renderShadowReport(report).utf8))
    exit(report.exitStatus)
case "migrate-config":
    // dispatcher.json from the Node dispatcher's config.json and overrides file (CF-368). Reads them, writes only the output.
    let usage = "usage: cherry-agent migrate-config CONFIG_JSON [OVERRIDES_JSON] [--out PATH] [--core CORE_MJS] [--mode off|shadow|live]"
    for name in ["--out", "--core", "--mode"] where args.contains(name) {
        guard let value = option(name), !value.hasPrefix("--") else { fail("\(name) needs a value.\n\(usage)") }
    }
    var files: [String] = [], i = 0
    while i < args.count {
        if ["--out", "--core", "--mode"].contains(args[i]) { i += 2; continue }
        if !args[i].hasPrefix("--") { files.append(args[i]) }
        i += 1
    }
    guard let configPath = files.first, files.count <= 2 else { fail(usage) }
    guard let config = FileManager.default.contents(atPath: configPath) else { fail("Could not read \(configPath)") }
    let configDir = URL(fileURLWithPath: configPath).deletingLastPathComponent()
    // Without a second file, the overrides file config.json names, when it is there.
    var overridesPath = files.count == 2 ? files[1] : nil
    if overridesPath == nil, let named = (try? JSONValue.parse(config))?["overrides"]?.string {
        let path = named.hasPrefix("~/") ? home.appendingPathComponent(String(named.dropFirst(2))).path : named
        if FileManager.default.fileExists(atPath: path) { overridesPath = path; say("overrides: \(path), as config.json names it") }
    }
    var overrides: Data?
    if let path = overridesPath {
        guard let data = FileManager.default.contents(atPath: path) else { fail("Could not read \(path)") }
        overrides = data
    }
    // core.mjs's fixed title regexes, from --core or from lib/core.mjs beside config.json.
    let corePath = option("--core") ?? configDir.appendingPathComponent("lib/core.mjs").path
    var patterns: [String: String] = [:]
    if let core = try? String(contentsOfFile: corePath, encoding: .utf8) { patterns = nodeTitlePatterns(core: core) }
    else if option("--core") != nil { fail("Could not read \(corePath)") }
    guard let mode = DispatcherMode(rawValue: option("--mode") ?? "off") else { fail("--mode takes off, shadow or live.\n\(usage)") }
    let out = URL(fileURLWithPath: option("--out") ?? DispatcherConfig.defaultURL(home: home).path)
    do {
        let migrated = try migrateConfig(config: config, overrides: overrides, titlePatterns: patterns, mode: mode)
        for note in migrated.notes { say(note) }
        let data = try migrated.config.fileData()
        // Never write a file the dispatcher would reject on reload.
        if case .failure(let e) = DispatcherConfig.load(data) { fail("config rejected: \(e.reason)") }
        try FileManager.default.createDirectory(at: out.deletingLastPathComponent(), withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: out.path) {
            let backup = out.path + ".bak"
            try? FileManager.default.removeItem(atPath: backup)
            try FileManager.default.copyItem(atPath: out.path, toPath: backup)
            say("kept the old file as \(backup)")
        }
        try data.write(to: out, options: .atomic)
        say("wrote \(out.path): \(migrated.config.businesses.count) businesses, \(migrated.config.repos.count) repos, mode \(mode.rawValue)")
    } catch { fail("\(error)") }
default:
    say("""
    cherry-agent --version
    cherry-agent paths [--data FOLDER] [--db PATH] [--socket PATH] [--dispatcher FOLDER]
    cherry-agent install [--from AGENT_BINARY] [--label LABEL] [--migrate-label OLD_LABEL]
    cherry-agent uninstall [--label LABEL]
    cherry-agent serve [--data FOLDER] [--db PATH] [--socket PATH] [--dispatcher FOLDER] [--remote-port N]
    cherry-agent import --board FILE --actions FILE [--db PATH]
    cherry-agent rewrite-state STATE_JSON [--db PATH]
    cherry-agent import-state STATE_JSON [--db PATH] [--socket PATH]
    cherry-agent rewrite-ids FILE... [--to-trello] [--db PATH]
    cherry-agent changes --since ISO_DATE [--db PATH]
    cherry-agent shadow-compare --node EVENTS_JSONL --swift SHADOW_EVENTS_JSONL [--known FILE] [--since ISO_DATE]
    cherry-agent migrate-config CONFIG_JSON [OVERRIDES_JSON] [--out PATH] [--core CORE_MJS] [--mode off|shadow|live]
    cherry-agent device add NAME | device list | device remove NAME
    """)
}
