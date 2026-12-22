import ApplicationServices
import Darwin
import Foundation

struct Failure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

func stamp() -> UInt64 { DispatchTime.now().uptimeNanoseconds }

func emit(_ event: [String: Any]) throws {
    let data = try JSONSerialization.data(withJSONObject: event, options: [.sortedKeys])
    FileHandle.standardOutput.write(data + Data([10]))
}

func attribute<T>(_ element: AXUIElement, _ name: String) -> T? {
    var result: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, name as CFString, &result) == .success else { return nil }
    return result as? T
}

struct Board {
    let app: AXUIElement

    func elements() -> [String: AXUIElement] {
        var pending: [AXUIElement] = attribute(app, kAXWindowsAttribute) ?? []
        var found: [String: AXUIElement] = [:]
        while let element = pending.popLast() {
            let names = [kAXIdentifierAttribute, kAXChildrenAttribute] as CFArray
            var reply: CFArray?
            guard AXUIElementCopyMultipleAttributeValues(element, names, [], &reply) == .success,
                  let values = reply as? [Any], values.count == 2 else { continue }
            if let id = values[0] as? String, id.hasPrefix("perf-") {
                found[id] = element
                if id.hasPrefix("perf-card|") { continue }
            }
            pending.append(contentsOf: values[1] as? [AXUIElement] ?? [])
        }
        return found
    }

    func wait<T>(_ endpoint: String, _ read: ([String: AXUIElement]) -> T?) throws -> T {
        let deadline = stamp() + 30_000_000_000
        var listed: [String] = []
        while stamp() < deadline {
            let current = elements()
            if let value = read(current) { return value }
            listed = current.keys.sorted()
            usleep(5_000)
        }
        throw Failure("Timed out at \(endpoint). Observed \(listed.prefix(55))")
    }

    func button(_ id: String) throws -> AXUIElement {
        try wait(id) { $0[id] }
    }

    func projectButton(_ project: String) throws -> AXUIElement {
        let id = "perf-project|\(project)"
        // The sidebar is shallow. Find its button without walking the card tree.
        var pending: [AXUIElement] = attribute(app, kAXWindowsAttribute) ?? []
        var index = 0
        while index < pending.count {
            let node = pending[index]
            index += 1
            if attribute(node, kAXIdentifierAttribute) == id { return node }
            pending.append(contentsOf: attribute(node, kAXChildrenAttribute) ?? [])
        }
        throw Failure("Missing project button \(id)")
    }

    func press(_ button: AXUIElement) throws {
        guard attribute(button, kAXEnabledAttribute) == true else { throw Failure("AX button is disabled") }
        let status = AXUIElementPerformAction(button, kAXPressAction as CFString)
        guard status == .success else { throw Failure("AXPress failed with \(status.rawValue)") }
    }
}

func usage(_ pid: pid_t) throws -> rusage_info_v2 {
    var info = rusage_info_v2()
    let status = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V2, $0) }
    }
    guard status == 0, info.ri_resident_size > 0 else { throw Failure("Could not sample app PID \(pid)") }
    return info
}

func processReading(_ pid: pid_t) throws -> [UInt64] {
    let info = try usage(pid)
    return [stamp(), info.ri_user_time + info.ri_system_time, info.ri_resident_size]
}

func processStart(_ pid: pid_t) throws -> UInt64 {
    var base = mach_timebase_info_data_t()
    mach_timebase_info(&base)
    let ticks = try usage(pid).ri_proc_start_abstime
    let denominator = UInt64(base.denom), numerator = UInt64(base.numer)
    return (ticks / denominator) * numerator + (ticks % denominator) * numerator / denominator
}

func report(_ action: String, _ repetition: Int, _ start: UInt64, _ identity: [String]) throws {
    try emit(["action": action, "index": repetition, "start_ns": start, "end_ns": stamp(), "observed": identity])
}

func rapidSelection(_ board: Board, projects: [String], card: String) throws {
    let sequence = [projects[0], projects[1], projects[0]]
    for (index, project) in sequence.enumerated() {
        let started = stamp()
        // SwiftUI may replace an AX object after a selection. Look up each button when pressing it.
        try board.press(board.projectButton(project))
        try report("rapid-press", index, started, [project])
    }
    let project = projects[0]
    let start = stamp()
    let identity = try board.wait("final rapid selection") { nodes -> [String]? in
        let other = nodes.keys.contains { $0.hasPrefix("perf-card|") && !$0.hasPrefix("perf-card|\(project)|") }
        return !other && nodes["perf-card|\(project)|\(card)"] != nil ? [project, card] : nil
    }
    try report("rapid-final", 0, start, identity)
}

func drive() throws {
    guard AXIsProcessTrusted() else { throw Failure("The terminal process needs macOS Accessibility access") }
    let args = CommandLine.arguments
    let rapid = args.count == 11 && args[10] == "--rapid"
    guard args.count == 10 || rapid, let pid = pid_t(args[1]),
          let repeats = Int(args[3]), let idleSeconds = Int(args[4]), let gap = UInt32(args[5]) else {
        throw Failure("Expected PID, executable, repetitions, idle seconds, profile gap, and two project/card pairs")
    }
    var path = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
    guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { throw Failure("Cannot identify the launched executable") }
    let actual = URL(fileURLWithPath: String(cString: path)).resolvingSymlinksInPath()
    let expected = URL(fileURLWithPath: args[2]).resolvingSymlinksInPath()
    guard actual.path == expected.path else { throw Failure("Launch Services selected a different build") }
    let projects = [args[6], args[8]], cards = [args[7], args[9]]
    let launched = try processStart(pid)
    let app = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(app, 2)
    let board = Board(app: app)
    let boot = try board.wait("overview and both project buttons") { nodes -> [String]? in
        guard nodes["perf-overview"] != nil else { return nil }
        let ready = projects.allSatisfy { attribute(nodes["perf-project|\($0)"] ?? app, kAXEnabledAttribute) == true }
        return ready ? projects : nil
    }
    try report("launch", 0, launched, boot)
    if gap > 0 { sleep(gap) }
    try board.press(board.button("perf-screen|Board"))

    for index in 0..<repeats {
        let project = projects[index % 2], card = cards[index % 2]
        let projectButton = try board.button("perf-project|\(project)")
        let selected = stamp()
        try board.press(projectButton)
        let tileID = "perf-card|\(project)|\(card)"
        let tile = try board.wait(tileID) { nodes -> AXUIElement? in
            let other = nodes.keys.contains { $0.hasPrefix("perf-card|") && !$0.hasPrefix("perf-card|\(project)|") }
            return other ? nil : nodes[tileID]
        }
        let tileIdentity: String? = attribute(tile, kAXIdentifierAttribute)
        try report("select", index, selected, Array((tileIdentity ?? "").components(separatedBy: "|").dropFirst()))
        if gap > 0 { sleep(gap) }

        let opened = stamp()
        try board.press(tile)
        var descriptionAt: UInt64?
        var commentsAt: UInt64?
        let details = try board.wait("description and comments for \(card)") { nodes -> [String]? in
            let now = stamp()
            let hasDescription = nodes["perf-description|\(card)"] != nil
            if hasDescription, descriptionAt == nil { descriptionAt = now }
            let prefix = "perf-comments|\(card)|"
            guard let state = nodes.keys.first(where: { $0.hasPrefix(prefix) }),
                  let count = Int(state.dropFirst(prefix.count)), count >= 0 else { return nil }
            if commentsAt == nil { commentsAt = now }
            guard hasDescription else { return nil }
            return [project, card, String(count)]
        }
        try emit(["action": "detail", "index": index, "start_ns": opened, "end_ns": stamp(), "observed": details,
                  "description_ns": descriptionAt!, "comments_ns": commentsAt!])
        if gap > 0 { sleep(gap) }
        try board.press(board.button("perf-close"))
        _ = try board.wait("closed details") { $0["perf-close"] == nil ? true : nil }
    }

    sleep(5)
    var points = [try processReading(pid)]
    let deadline = points[0][0] + UInt64(idleSeconds) * 1_000_000_000
    while points.last![0] < deadline {
        let now = stamp()
        if now < deadline { usleep(useconds_t(min(1_000_000, (deadline - now + 999) / 1_000))) }
        points.append(try processReading(pid))
    }
    try emit(["action": "idle", "points": points])
    if rapid { try rapidSelection(board, projects: projects, card: cards[0]) }
}

do {
    try drive()
} catch {
    FileHandle.standardError.write(Data("\(error)\n".utf8))
    exit(1)
}
