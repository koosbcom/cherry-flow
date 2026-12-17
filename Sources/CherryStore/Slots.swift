import Foundation
import CherryCore
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

// CF-375: the heavy-command limiter that the old slot-run.sh script used to be. CherryAgent keeps the table; `cherry-flow slot run`
// asks for a slot, runs the command and gives it back. The agent serves one request at a time, so a take never blocks:
// a refused caller waits in line and asks again. First come, first served, as slot-run.sh did.

/// One slot in use.
public struct SlotHolder: Equatable, Sendable {
    public var id: String
    public var pid: Int32
    public var command: String
    public var since: Date
}

/// The answer to a take: the slot, or nil while every slot is in use.
public struct SlotTake: Equatable, Sendable {
    public var granted: SlotHolder?
    public var slots: Int
    public var slotMinutes: Int
    public var holders: [SlotHolder]
}

/// Whether a process still runs. EPERM means it runs under someone else.
public func processAlive(_ pid: Int32) -> Bool { pid > 0 && (kill(pid, 0) == 0 || errno == EPERM) }

public final class Slots: @unchecked Sendable {
    /// The dispatcher.json the limits come from, read again at each request.
    let config: URL
    let now: () -> Date
    let alive: (Int32) -> Bool
    let log: (String) -> Void
    private let lock = NSLock()
    private var loader = DispatcherConfigLoader()
    private var holders: [SlotHolder] = []
    /// Refused callers in arrival order, with when each last asked.
    private var line: [(pid: Int32, seen: Date)] = []
    /// The last config line logged, so a waiter asking twice a second does not repeat it.
    private var lastConfigLog: String?
    /// A waiter that stops asking for this long loses its place.
    static let waiterTimeout: TimeInterval = 60

    public init(config: URL, now: @escaping () -> Date = Date.init, alive: @escaping (Int32) -> Bool = processAlive, log: @escaping (String) -> Void = { _ in }) {
        self.config = config; self.now = now; self.alive = alive; self.log = log
    }

    /// `slots` and `slotMinutes` from the file. Missing keys or no file: 3 and 45. A file the checks refuse: the last one accepted.
    public func limits() -> (slots: Int, minutes: Int) {
        lock.withLock { unlockedLimits() }
    }

    private func unlockedLimits() -> (slots: Int, minutes: Int) {
        if let data = try? Data(contentsOf: config) {
            let accepted = loader.reload(data) { [self] line in
                if line != lastConfigLog { log(line) }
                lastConfigLog = line
            }
            if accepted { lastConfigLog = nil }
        } else if FileManager.default.fileExists(atPath: config.path) == false {
            loader = DispatcherConfigLoader(active: DispatcherConfig())
        }
        let c = loader.active ?? DispatcherConfig()
        return (max(1, c.slots), max(1, c.slotMinutes))
    }

    /// Frees slots whose owner is gone or whose time ran out.
    private func prune(minutes: Int, at t: Date) {
        holders.removeAll { h in
            let expired = t.timeIntervalSince(h.since) >= TimeInterval(minutes * 60)
            let gone = !alive(h.pid)
            if expired { log("slot \(h.id) expired (pid \(h.pid))") } else if gone { log("slot \(h.id) freed: pid \(h.pid) exited") }
            return expired || gone
        }
        line.removeAll { !alive($0.pid) || t.timeIntervalSince($0.seen) > Slots.waiterTimeout }
    }

    public func take(pid: Int32, command: String) -> SlotTake {
        lock.withLock {
            let (slots, minutes) = unlockedLimits(), t = now()
            if let i = line.firstIndex(where: { $0.pid == pid }) { line[i].seen = t } else { line.append((pid, t)) }
            prune(minutes: minutes, at: t)
            var granted: SlotHolder?
            // Only the first in line may take a free slot, so a newcomer never jumps someone who waited.
            if holders.count < slots, line.first?.pid == pid {
                line.removeFirst()
                let h = SlotHolder(id: UUID().uuidString.lowercased(), pid: pid, command: command, since: t)
                holders.append(h)
                granted = h
            }
            return SlotTake(granted: granted, slots: slots, slotMinutes: minutes, holders: holders)
        }
    }

    /// Gives a slot back. False when it was already free.
    @discardableResult public func release(_ id: String) -> Bool {
        lock.withLock {
            guard let i = holders.firstIndex(where: { $0.id == id }) else { return false }
            holders.remove(at: i)
            return true
        }
    }

    /// Stops waiting, for a caller that gives up.
    public func leaveLine(pid: Int32) { lock.withLock { line.removeAll { $0.pid == pid } } }

    public func status() -> SlotTake {
        lock.withLock {
            let (slots, minutes) = unlockedLimits()
            prune(minutes: minutes, at: now())
            return SlotTake(granted: nil, slots: slots, slotMinutes: minutes, holders: holders)
        }
    }

    // MARK: JSON the routes send

    static func json(_ h: SlotHolder) -> [String: Any] {
        ["id": h.id, "pid": Int(h.pid), "command": h.command, "since": ISO8601DateFormatter().string(from: h.since)]
    }
    static func json(_ t: SlotTake) -> [String: Any] {
        var o: [String: Any] = ["slots": t.slots, "slotMinutes": t.slotMinutes, "holders": t.holders.map(json)]
        if let g = t.granted { o["granted"] = json(g) }
        return o
    }
}

// MARK: cherry-flow slot

public let slotUsage = """
usage: cherry-flow slot run -- COMMAND [ARG…]
       cherry-flow slot status
Runs COMMAND once one of CherryAgent's slots is free (dispatcher.json: slots, slotMinutes) and exits with its status.
"""

/// How `cherry-flow slot run` starts the command: stdin, stdout and stderr inherited; returns its exit status.
public protocol SlotSpawner { func run(_ command: [String]) -> Int32 }

public struct InheritingSpawner: SlotSpawner {
    public init() {}
    public func run(_ command: [String]) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        p.arguments = command
        do { try p.run() } catch { FileHandle.standardError.write(Data("cherry-flow: could not start \(command[0]): \(error)\n".utf8)); return 127 }
        p.waitUntilExit()
        // A command killed by a signal exits as a shell reports it.
        return p.terminationReason == .uncaughtSignal ? 128 + p.terminationStatus : p.terminationStatus
    }
}

/// Whether anything listens on the socket: false when the file is missing or the connect is refused.
public func agentReachable(_ socket: String) -> Bool { AgentServer.answers(socket) }

/// `cherry-flow slot …`. Exit codes: the command's own for `run`, 0 for `status`, 1 when the agent can't be reached for
/// `status`, 2 for wrong use or an agent that answered with an error (then nothing runs).
public func runSlotCommand(_ args: [String], socket: String, call: AgentCall, pid: Int32, spawner: SlotSpawner,
                           poll: TimeInterval = 0.5, stdout: (String) -> Void, stderr: (String) -> Void) -> Int32 {
    guard args.first == "slot", args.count >= 2 else { stderr(slotUsage); return 2 }
    func object(_ d: Data) -> [String: Any]? { try? JSONSerialization.jsonObject(with: d) as? [String: Any] }
    func failure(_ r: (status: Int, data: Data)?, _ what: String) -> Int32 {
        let why = r.flatMap { object($0.data)?["error"] as? String } ?? (r.map { "HTTP \($0.status)" } ?? "no reply")
        stderr("cherry-flow: CherryAgent could not \(what): \(why). Nothing ran.")
        return 2
    }
    switch args[1] {
    case "status":
        guard args.count == 2 else { stderr(slotUsage); return 2 }
        guard agentReachable(socket) else { stderr("cherry-flow: agent not reachable at \(socket)"); return 1 }
        let r = call("GET", "/agent/slots", nil)
        guard let r, r.status == 200, let o = object(r.data) else { return failure(r, "list the slots") }
        let holders = o["holders"] as? [[String: Any]] ?? []
        var lines = ["slots \(holders.count)/\(o["slots"] as? Int ?? 0), \(o["slotMinutes"] as? Int ?? 0) min each"]
        for h in holders { lines.append("\(h["pid"] as? Int ?? 0)\t\(h["since"] as? String ?? "")\t\(h["command"] as? String ?? "")") }
        stdout(lines.joined(separator: "\n"))
        return 0
    case "run":
        guard args.count >= 4, args[2] == "--" else { stderr(slotUsage); return 2 }
        let command = Array(args[3...])
        // Decided 2026-12-17: an agent that is not there means the command runs without a slot.
        guard agentReachable(socket) else {
            stderr("cherry-flow: agent not reachable at \(socket); running without a slot")
            return spawner.run(command)
        }
        let body = try? JSONSerialization.data(withJSONObject: ["pid": Int(pid), "command": command.joined(separator: " ")], options: [.sortedKeys])
        var said = false, id: String?
        while id == nil {
            let r = call("POST", "/agent/slots/take", body)
            guard let r, r.status == 200, let o = object(r.data) else { return failure(r, "give a slot") }
            if let g = o["granted"] as? [String: Any], let gid = g["id"] as? String { id = gid; break }
            if !said {
                stderr("cherry-flow: waiting for a slot (\((o["holders"] as? [Any])?.count ?? 0) of \(o["slots"] as? Int ?? 0) in use)")
                said = true
            }
            Thread.sleep(forTimeInterval: poll)
        }
        let code = spawner.run(command)
        let release = try? JSONSerialization.data(withJSONObject: ["id": id!], options: [])
        if let r = call("POST", "/agent/slots/release", release), r.status != 200 { stderr("cherry-flow: the slot was already free (HTTP \(r.status))") }
        return code
    default:
        stderr(slotUsage)
        return 2
    }
}
