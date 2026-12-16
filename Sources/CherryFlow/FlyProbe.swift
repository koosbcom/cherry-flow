import AppKit
import CherryCore
import QuartzCore

/// `--sample --fly-probe 24` (CF-335): times the Create sequence on a planned feature of that many cards (3 or more: the
/// smallest feature is a build card, the end-to-end card and the rollout). The sample board keeps everything in memory, so
/// nothing is read from or written to a real board. The flow opens on the review and Create runs by itself. From the pill
/// appearing to the flow closing it records the frame times and how long the main thread stays busy in one go; after the flow
/// closes, with `--fly-probe-input` and its driver script, it takes a real click on Board and real wheel events on the board, and times both until they are on screen. Then the app quits: 0 when it measured, 1 when Create failed or
/// the probe was cut short, 2 for a wrong command line.
///
/// `--fly-probe-still` turns Reduce Motion on for this process only (as `-reduceMotion YES` does), so SwiftUI's
/// `accessibilityReduceMotion` is true in every view, as with the system setting on; the system setting is not changed. `--fly-probe-timeline` lists every
/// hitch. `--fly-probe-refuse` plans a feature the check blocks, to see the probe stop when Create fails. `--fly-probe-record <file.mov>` films the window (only its rectangle, brought to the front) with `screencapture`.
@MainActor enum FlyProbe {
    /// The card count asked for; nil without `--fly-probe`.
    static let cards: Int? = {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--fly-probe") else { return nil }
        guard args.contains("--sample") else { fail(2, "--fly-probe needs --sample: it runs on the sample board only") }
        guard i + 1 < args.count, let n = Int(args[i + 1]), n >= 3 else {
            fail(2, "--fly-probe needs a card count of 3 or more (a build card, the end-to-end card and the rollout)")
        }
        return n
    }()
    private static let record: String? = {
        let args = CommandLine.arguments
        guard cards != nil, let i = args.firstIndex(of: "--fly-probe-record"), i + 1 < args.count else { return nil }
        return args[i + 1]
    }()
    /// Until the probe has pressed Create once.
    static var pending = cards != nil
    private static var meter: FrameMeter?
    private static var tallies: [String: Int] = [:]
    /// When the flow closed, on the host clock (`CACurrentMediaTime`, the same clock as `mach_absolute_time`).
    private static var closedAt: CFTimeInterval?
    /// AppKit text fields in the window while the flow is open; once all have left, the flow's overlay is gone.
    private static var flowFields: [Weak] = []
    private static var settle = "close settle: not measured"
    struct Weak { weak var view: NSView? }

    private static func fields() -> [Weak] {
        var found: [Weak] = []
        func walk(_ v: NSView) { if v is NSTextView || v is NSTextField { found.append(Weak(view: v)) }; v.subviews.forEach(walk) }
        if let content = window?.contentView { walk(content) }
        return found
    }

    static func fail(_ code: Int32, _ why: String) -> Never {
        FileHandle.standardError.write(Data("fly-probe: \(why)\n".utf8))
        exit(code)
    }

    /// Counts how often a piece of work ran while the cards flew. Does nothing outside the probe.
    static func tally(_ key: String) {
        guard meter != nil else { return }
        tallies[key, default: 0] += 1
    }

    private static var window: NSWindow? { NSApp.windows.first { $0.isVisible && $0.canBecomeMain } }

    /// The pill is there: the flight starts now.
    static func mark() {
        guard cards != nil, let view = window?.contentView else { return }
        tallies = [:]
        meter = FrameMeter(view)
    }

    /// Names a moment of the flight, so the printed hitches say what they follow.
    static func note(_ name: String) {
        if name == "flow closes" { closedAt = CACurrentMediaTime() }
        meter?.note(name)
    }

    /// A line the driver script reads at once: unbuffered, unlike `print` into a pipe.
    private static func say(_ line: String) { FileHandle.standardOutput.write(Data((line + "\n").utf8)) }

    /// Presses Create, waits for the cards to land and the flow to close, then scrolls and clicks, prints, and quits.
    static func run(cards: Int, create: () -> Void, closed: @escaping () -> Bool, screen: @escaping () -> Screen, reduceMotion: Bool) async {
        do {
            NSApp.activate(ignoringOtherApps: true) // in front: a covered window draws no frames to measure
            window?.makeKeyAndOrderFront(nil)
            try await wait(upTo: .seconds(5)) { window?.isKeyWindow == true && NSApp.isActive }
            let film = try await startFilming()
            flowFields = fields()
            create()
            // Create succeeded once the pill is there (`mark`); a refusal leaves the review open with no pill.
            try await wait(upTo: .seconds(20)) { meter != nil }
            guard meter != nil else { fail(1, "Create did not succeed, so there is nothing to measure") }
            try await wait(upTo: .seconds(20)) { closed() }
            guard closed() else { fail(1, "the flow did not close after Create") }
            let flight = meter?.stop()
            let counted = tallies
            meter = nil
            // S5 starts once the close has settled: the flow's own AppKit fields have left the window (its overlay is gone)
            // and at least 1 s has passed since the flow closed, whichever is later.
            let closing = CACurrentMediaTime()
            try await wait(upTo: .seconds(5)) { !flowFields.isEmpty && flowFields.allSatisfy { $0.view?.window == nil } }
            let gone = flowFields.allSatisfy { $0.view?.window == nil }
            let since = CACurrentMediaTime() - (closedAt ?? closing)
            if since < 1 { try await Task.sleep(for: .milliseconds(Int((1 - since) * 1000))) }
            settle = String(format: "close settle: %.0f ms (from the flow closing to the click being asked for; overlay %@ %.0f ms after the flow closed)",
                            (CACurrentMediaTime() - (closedAt ?? closing)) * 1000, gone ? "gone" : "NOT gone (\(flowFields.count) fields watched)", since * 1000)
            let input = try await clickAndScroll(screen: screen)
            let after = try await lateness(for: .seconds(1))
            if let film, let record {
                film.waitUntilExit()
                guard film.terminationStatus == 0, FileManager.default.fileExists(atPath: record) else {
                    fail(1, "screencapture could not save \(record) (exit \(film.terminationStatus))")
                }
            }
            print("fly-probe cards=\(cards) reduceMotion(SwiftUI)=\(reduceMotion) reduceMotion(AppKit)=\(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)")
            if let flight {
                print("flight: " + flight.line)
                print("main:   " + flight.mainLine)
                if CommandLine.arguments.contains("--fly-probe-timeline") { print(flight.timeline) }
            }
            print(settle)
            print(input)
            print(String(format: "after:  the main thread answered within %.1f ms (worst) and %.1f ms (p95) in the second after", after.worst, after.p95))
            print("work during flight: " + (counted.isEmpty ? "none counted" : counted.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ")))
            if let record { print("recorded: \(record)") }
            exit(0)
        } catch {
            fail(1, "cut short before it finished (\(error))")
        }
    }

    /// Polls until `done`, at most `limit`. Throws when the task is cancelled.
    private static func wait(upTo limit: Duration, _ done: () -> Bool) async throws {
        let end = ContinuousClock.now + limit
        while !done() && ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(20)) }
    }

    /// With `--fly-probe-record`: the window to the front at a fixed size, and `screencapture` filming its rectangle only.
    private static func startFilming() async throws -> Process? {
        guard let record, let window, let screen = window.screen ?? NSScreen.main else { return nil }
        window.setFrame(NSRect(x: screen.frame.minX + 40, y: screen.frame.maxY - 40 - 820, width: 1240, height: 820), display: true)
        window.orderFrontRegardless()
        try await Task.sleep(for: .milliseconds(500))
        let f = window.frame, top = NSScreen.screens[0].frame.maxY - f.maxY // screencapture counts from the top left
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        p.arguments = ["-x", "-v", "-V", "9", "-R", "\(Int(f.minX)),\(Int(top)),\(Int(f.width)),\(Int(f.height))", record]
        try p.run()
        try await Task.sleep(for: .seconds(1)) // filming has started
        return p
    }

    /// S5 with real input: the probe says where to click and where to scroll (`fly-probe: click x y`, `fly-probe: scroll x y`, in
    /// screen points from the top left), and `scripts/fly-probe-input.swift` sends a real click and real wheel events there
    /// through the window server. The probe sees each one arrive and times it until its result is on screen. Without that
    /// script (no `--fly-probe-input`) S5 is not checked.
    private static func clickAndScroll(screen: () -> Screen) async throws -> String {
        guard CommandLine.arguments.contains("--fly-probe-input") else { return "input:  not checked (run through scripts/fly-probe-input.swift)" }
        guard let window, let content = window.contentView else { fail(1, "no window to click or scroll: \(NSApp.windows.map { "\($0.title) visible=\($0.isVisible) main=\($0.canBecomeMain)" })") }
        // In front and key, as a window is when a person clicks into it; otherwise the first click only brings it forward.
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        try await wait(upTo: .seconds(2)) { window.isKeyWindow && NSApp.isActive }
        guard window.isKeyWindow else { fail(1, "the window did not become key, so a click would only bring it forward") }
        if let closedAt { say(String(format: "fly-probe: closed %.6f", closedAt)) }
        var clicks: [CFTimeInterval] = [], wheel: [CFTimeInterval] = []
        let monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .scrollWheel]) { e in
            if e.type == .leftMouseDown { clicks.append(CACurrentMediaTime()) } else { wheel.append(CACurrentMediaTime()) }
            return e
        }
        defer { if let monitor { NSEvent.removeMonitor(monitor) } }
        func ask(_ what: String, at p: NSPoint) {
            let on = window.convertPoint(toScreen: p)
            say("fly-probe: \(what) \(Int(on.x)) \(Int(NSScreen.screens[0].frame.maxY - on.y))")
        }
        // The Board row in the sidebar (RootView's Sidebar: a 10 pt margin, 46 pt above the rows, rows 36 pt tall and 2 pt apart).
        let rowTop = 10 + 46 + CGFloat(Screen.allCases.firstIndex(of: .board) ?? 2) * 38
        // A click that does not open the board within 250 ms counts as lost and the probe asks again. Lost clicks are reported,
        // not failed: RootView's close morph ignores clicks for about 1 s, which predates CF-335 and is a follow-up.
        var lost = 0
        while screen() != .board {
            guard lost < 20 else { fail(1, "20 clicks on Board did not open the board (key=\(window.isKeyWindow) active=\(NSApp.isActive))") }
            let before = clicks.count
            ask("click", at: NSPoint(x: 120, y: content.bounds.height - rowTop - 18))
            try await wait(upTo: .seconds(5)) { clicks.count > before }
            guard clicks.count > before else { fail(1, "no click arrived; run the probe through scripts/fly-probe-input.swift") }
            try await wait(upTo: .milliseconds(250)) { screen() == .board }
            if screen() != .board { lost += 1 }
        }
        let clickedAt = clicks.last ?? CACurrentMediaTime()
        await nextFrame(content)
        let boardAt = CACurrentMediaTime()
        say(String(format: "fly-probe: board %.6f", boardAt))
        let opened = (boardAt - clickedAt) * 1000

        let point = NSPoint(x: content.bounds.midX, y: content.bounds.midY)
        func scrollViews(_ v: NSView) -> [NSScrollView] { ((v as? NSScrollView).map { [$0] } ?? []) + v.subviews.flatMap(scrollViews) }
        let list = scrollViews(content).last { $0.convert($0.bounds, to: nil).contains(point) }
        let top = list?.documentVisibleRect.minY ?? 0
        ask("scroll", at: point)
        try await wait(upTo: .seconds(10)) { !wheel.isEmpty }
        guard let first = wheel.first else { fail(1, "no wheel event arrived") }
        // From the first wheel event to the first frame on which the board's list has moved.
        var moved: Double?
        for _ in 0..<60 where moved == nil {
            await nextFrame(content)
            if abs((list?.documentVisibleRect.minY ?? 0) - top) > 0.5 {
                let at = CACurrentMediaTime()
                say(String(format: "fly-probe: moved %.6f", at))
                moved = (at - first) * 1000
            }
        }
        try await Task.sleep(for: .seconds(1)) // the rest of the wheel events
        let distance = abs((list?.documentVisibleRect.minY ?? 0) - top)
        guard let moved else { fail(1, "\(wheel.count) wheel events arrived but the board did not move") }
        let line = String(format: "input:  %d click(s) on Board lost first; the one that worked: the board on screen %.1f ms after it arrived; %d real wheel events: the board moving on screen %.1f ms after the first arrived, %.0f pt in all (from dispatch: see the driver's S5 line)",
                          lost, opened, wheel.count, moved, distance)
        return line
    }
}

/// Waits for the window's next frame, at most 200 ms.
@MainActor private func nextFrame(_ view: NSView) async {
    final class Waiter: NSObject {
        var done: CheckedContinuation<Void, Never>?
        var link: CADisplayLink?
        @objc func tick(_ l: CADisplayLink) { finish() }
        func finish() { link?.invalidate(); link = nil; done?.resume(); done = nil }
    }
    let w = Waiter()
    await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
        w.done = c
        w.link = view.displayLink(target: w, selector: #selector(Waiter.tick(_:)))
        w.link?.add(to: .main, forMode: .common)
        Task { try? await Task.sleep(for: .milliseconds(200)); w.finish() }
    }
}

/// How late the main thread answers a 10 ms timer, over `span`: a click or a scroll waits as long.
@MainActor private func lateness(for span: Duration) async throws -> (worst: Double, p95: Double) {
    let end = CACurrentMediaTime() + Double(span.components.seconds)
    var late: [Double] = []
    while CACurrentMediaTime() < end {
        let start = CACurrentMediaTime()
        try await Task.sleep(for: .milliseconds(10))
        late.append(max(0, (CACurrentMediaTime() - start) * 1000 - 10))
    }
    let sorted = late.sorted()
    return (sorted.last ?? 0, sorted.isEmpty ? 0 : sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.95))])
}

/// Frame times from the window's display link (a gap is a frame not shown on time, whatever the cause: this app's main
/// thread, the window server, other apps), and how long each turn of this app's main thread runs (only this app's work).
@MainActor final class FrameMeter: NSObject {
    struct Report {
        var frames: Int, seconds: Double, hz: Double, dropped: Int, hitches: Int, worstMs: Double, p95Ms: Double
        var turns: Int, longestTurnMs: Double, turnsOverFrame: Int
        /// Each hitch and each named moment, in ms from the start.
        var timeline = ""
        var line: String {
            String(format: "%d frames in %.2f s at %.0f Hz, %d dropped (%.0f%%), %d hitches over 1.5 frames, worst %.1f ms, p95 %.1f ms",
                   frames, seconds, hz, dropped, frames + dropped > 0 ? 100 * Double(dropped) / Double(frames + dropped) : 0, hitches, worstMs, p95Ms)
        }
        var mainLine: String {
            String(format: "%d main-thread turns, longest %.1f ms, %d longer than one frame (%.1f ms)", turns, longestTurnMs, turnsOverFrame, 1000 / hz)
        }
    }
    private var link: CADisplayLink?
    private var observer: CFRunLoopObserver?
    private var stamps: [CFTimeInterval] = []
    private var turns: [(start: CFTimeInterval, ms: Double)] = []
    private var turnStart: CFTimeInterval?
    private var nominal: CFTimeInterval = 1.0 / 60
    private var notes: [(String, CFTimeInterval)] = []
    private let began = CACurrentMediaTime()

    func note(_ name: String) { notes.append((name, CACurrentMediaTime())) }

    init(_ view: NSView?) {
        super.init()
        link = view?.displayLink(target: self, selector: #selector(tick(_:)))
        link?.add(to: .main, forMode: .common)
        let activities = CFRunLoopActivity.afterWaiting.rawValue | CFRunLoopActivity.beforeWaiting.rawValue
        observer = CFRunLoopObserverCreateWithHandler(nil, activities, true, 0) { [weak self] _, activity in
            MainActor.assumeIsolated { self?.turn(activity) }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
    }

    private func turn(_ activity: CFRunLoopActivity) {
        let now = CACurrentMediaTime()
        if activity == .afterWaiting { turnStart = now } else if let s = turnStart { turns.append((s, (now - s) * 1000)); turnStart = nil }
    }

    @objc private func tick(_ link: CADisplayLink) {
        stamps.append(link.timestamp)
        if link.duration > 0 { nominal = link.duration }
    }

    func stop() -> Report {
        link?.invalidate(); link = nil
        if let observer { CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes) }
        observer = nil
        let gaps = zip(stamps.dropFirst(), stamps).map { $0 - $1 }.filter { $0 > 0 }
        let dropped = gaps.reduce(0) { $0 + max(0, Int(($1 / nominal).rounded()) - 1) }
        let sorted = gaps.sorted()
        let p95 = sorted.isEmpty ? 0 : sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.95))]
        var events = notes.map { (at: $0.1, text: $0.0) }
        for (end, gap) in zip(stamps.dropFirst(), gaps) where gap > nominal * 1.5 { events.append((end, String(format: "hitch %.0f ms", gap * 1000))) }
        for t in turns where t.ms > nominal * 1000 { events.append((t.start, String(format: "main thread busy %.1f ms", t.ms))) }
        let timeline = events.sorted { $0.at < $1.at }.map { String(format: "  %6.0f ms  %@", ($0.at - began) * 1000, $0.text) }.joined(separator: "\n")
        return Report(frames: gaps.count, seconds: (stamps.last ?? 0) - (stamps.first ?? 0), hz: 1 / nominal, dropped: dropped,
                      hitches: gaps.filter { $0 > nominal * 1.5 }.count, worstMs: (sorted.last ?? 0) * 1000, p95Ms: p95 * 1000,
                      turns: turns.count, longestTurnMs: turns.map(\.ms).max() ?? 0, turnsOverFrame: turns.filter { $0.ms > nominal * 1000 }.count,
                      timeline: timeline)
    }
}
