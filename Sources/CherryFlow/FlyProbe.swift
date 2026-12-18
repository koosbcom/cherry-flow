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
///
/// CF-419: `--fly-probe-objections` gives the sample plan one objection, so Create asks first and the probe answers Create anyway
/// in the real dialog. `--fly-probe-editor <ref>` opens that card in the inspector before Create. After the flow closes the probe
/// prints `order:` (when the inspector collapsed, the flight started and the toolbar came back, on the host clock) and, with
/// objections, whether Create started after the dialog was dismissed.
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
    /// `--fly-probe-objections`: the sample plan carries one objection, and the probe answers Create anyway (CF-419).
    static let objections = cards != nil && CommandLine.arguments.contains("--fly-probe-objections")
    /// The one objection the sample plan carries with `--fly-probe-objections`.
    static let objection = RefuterVerdict.Finding(card: "D1", problem: "Part 1 has no test for an empty cart")
    /// `--fly-probe-editor <ref>`: the card open in the inspector when Create is pressed (CF-419).
    static let editor: String? = {
        let args = CommandLine.arguments
        guard cards != nil, let i = args.firstIndex(of: "--fly-probe-editor") else { return nil }
        guard i + 1 < args.count, !args[i + 1].hasPrefix("--") else { fail(2, "--fly-probe-editor needs a card ref, such as D1") }
        return args[i + 1]
    }()
    /// The probe has pressed Create (or the dialog's Create anyway).
    private static var pressed = false
    /// The inspector is shown now, as PlanReviewView last reported it.
    private static var inspectorOpen = false
    private static var inspectorCollapsedAt: CFTimeInterval?
    private static var flightStartAt: CFTimeInterval?
    private static var toolbarShownAt: CFTimeInterval?
    /// True from Create anyway's action to the end of that main thread turn.
    private static var inDialogTurn = false
    private static var dialogAnsweredAt: CFTimeInterval?
    /// Whether Create started in a later turn than the dialog's answer; nil before it started.
    private static var createAfterDialog: Bool?
    private static var meter: FrameMeter?
    private static var tallies: [String: Int] = [:]
    /// When the flow closed, on the host clock (`CACurrentMediaTime`, the same clock as `mach_absolute_time`).
    private static var closedAt: CFTimeInterval?
    /// AppKit text fields in the window while the flow is open; once all have left, the flow's overlay is gone.
    /// The open flow's AppKit views over the Board row (see `over`); the close has settled once all have left the window.
    private static var cover: [Weak] = []
    private static var settle = "close settle: not measured"
    /// Clicks on Board, after the close settled, that did not open it: S5 fails when there is any.
    private static var lostClicks = 0
    struct Weak { weak var view: NSView? }

    /// The Board row in the sidebar (RootView's Sidebar: a 10 pt margin, 46 pt above the rows, rows 36 pt tall and 2 pt apart).
    private static func boardRow(_ content: NSView) -> NSPoint {
        let rowTop = 10 + 46 + CGFloat(Screen.allCases.firstIndex(of: .board) ?? 2) * 38
        return NSPoint(x: 120, y: content.bounds.height - rowTop - 18)
    }

    /// AppKit views that lie over the Board row and are wider than the sidebar: with the flow open, those are the flow's own
    /// (its file drop area covers the window). The sidebar's are narrower and the screen beside it starts right of the row.
    private static func over(_ content: NSView) -> [NSView] {
        let p = boardRow(content)
        var found: [NSView] = []
        func walk(_ v: NSView) {
            for c in v.subviews where !c.isHidden {
                let f = c.convert(c.bounds, to: content)
                if f.contains(p) && f.width > 400 { found.append(c) }
                walk(c)
            }
        }
        walk(content)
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
        if flightStartAt == nil { flightStartAt = CACurrentMediaTime() }
        tallies = [:]
        meter = FrameMeter(view)
    }

    /// Names a moment of the flight, so the printed hitches say what they follow.
    static func note(_ name: String) {
        if name == "flow closes" { closedAt = CACurrentMediaTime() }
        if name == "inspector wait timed out", cards != nil { FileHandle.standardError.write(Data("fly-probe: \(name)\n".utf8)) }
        meter?.note(name)
    }

    /// PlanReviewView's inspector was shown or collapsed. The first collapse after Create was pressed is `inspector-collapsed`.
    static func inspector(shown: Bool) {
        guard cards != nil else { return }
        inspectorOpen = shown
        if !shown, pressed, inspectorCollapsedAt == nil { inspectorCollapsedAt = CACurrentMediaTime() }
    }

    /// The flow closed in the model, so the window's toolbar is shown again.
    static func toolbarShown() {
        guard cards != nil, pressed, toolbarShownAt == nil else { return }
        toolbarShownAt = CACurrentMediaTime()
    }

    /// Create anyway's action runs: the dialog is dismissed in this turn.
    static func dialogAnswered() {
        guard cards != nil else { return }
        dialogAnsweredAt = CACurrentMediaTime()
        inDialogTurn = true
        DispatchQueue.main.async { inDialogTurn = false } // the end of this turn: main queue work runs in order
    }

    /// The flow's create(_:) begins.
    static func createStarted() {
        guard cards != nil, dialogAnsweredAt != nil, createAfterDialog == nil else { return }
        createAfterDialog = !inDialogTurn
    }

    /// With `--fly-probe-objections`: presses Create anyway in the dialog, as a click would.
    private static func answerDialog() async throws {
        let title = String(localized: "Create anyway", table: "Feature", bundle: .cherry)
        func button() -> NSButton? {
            func walk(_ v: NSView) -> NSButton? {
                if let b = v as? NSButton, b.title == title, b.isEnabled { return b }
                for c in v.subviews { if let b = walk(c) { return b } }
                return nil
            }
            for w in NSApp.windows where w.isVisible { if let v = w.contentView, let b = walk(v) { return b } }
            return nil
        }
        try await wait(upTo: .seconds(5)) { button() != nil }
        guard let b = button() else { fail(1, "the Create anyway dialog did not appear") }
        b.performClick(nil)
    }

    private static func stamp(_ t: CFTimeInterval?) -> String { t.map { String(format: "%.6f", $0) } ?? "none" }

    /// A line the driver script reads at once: unbuffered, unlike `print` into a pipe.
    private static func say(_ line: String) { FileHandle.standardOutput.write(Data((line + "\n").utf8)) }

    /// Presses Create, waits for the cards to land and the flow to close, then scrolls and clicks, prints, and quits.
    static func run(cards: Int, create: () -> Void, closed: @escaping () -> Bool, screen: @escaping () -> Screen, reduceMotion: Bool) async {
        do {
            NSApp.activate(ignoringOtherApps: true) // in front: a covered window draws no frames to measure
            window?.makeKeyAndOrderFront(nil)
            try await wait(upTo: .seconds(5)) { window?.isKeyWindow == true && NSApp.isActive }
            let film = try await startFilming()
            if let ref = editor {
                try await wait(upTo: .seconds(15)) { inspectorOpen }
                guard inspectorOpen else { fail(1, "the card \(ref) did not open in the inspector") }
                try await Task.sleep(for: .milliseconds(500)) // the inspector has settled, as when a person reads the card
            }
            if let content = window?.contentView { cover = over(content).map { Weak(view: $0) } }
            pressed = true
            create()
            if objections { try await answerDialog() }
            // Create succeeded once the pill is there (`mark`); a refusal leaves the review open with no pill.
            try await wait(upTo: .seconds(20)) { meter != nil }
            guard meter != nil else { fail(1, "Create did not succeed, so there is nothing to measure") }
            try await wait(upTo: .seconds(20)) { closed() }
            guard closed() else { fail(1, "the flow did not close after Create") }
            say("flow closed")
            let flight = meter?.stop()
            let counted = tallies
            meter = nil
            // S5 starts once the close has settled: the AppKit views the open flow had over the Board row (its file drop area,
            // there until SwiftUI removes the overlay) have left the window with nothing over the row in their place, and at
            // least 1 s has passed since the flow closed, whichever is later. Without that evidence the probe fails.
            let closing = closedAt ?? CACurrentMediaTime()
            guard !cover.isEmpty else { fail(1, "close settle: no AppKit view of the open flow was found over the Board row, so its removal cannot be confirmed") }
            func cleared() -> Bool {
                guard let content = window?.contentView, cover.allSatisfy({ $0.view?.window == nil }) else { return false }
                return over(content).isEmpty
            }
            try await wait(upTo: .seconds(5)) { cleared() }
            guard cleared() else { fail(1, String(format: "close settle: the flow's view over the Board row was still there %.0f ms after the flow closed", (CACurrentMediaTime() - closing) * 1000)) }
            let gone = CACurrentMediaTime() - closing
            if gone < 1 { try await Task.sleep(for: .milliseconds(Int((1 - gone) * 1000))) }
            settle = String(format: "close settle: %.0f ms (the flow closing to the click being asked for; the flow's %d view(s) over the Board row left the window %.0f ms after it closed, nothing in their place)",
                            (CACurrentMediaTime() - closing) * 1000, cover.count, gone * 1000)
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
            print("order: inspector-collapsed=\(stamp(inspectorCollapsedAt)) flight-start=\(stamp(flightStartAt)) toolbar-shown=\(stamp(toolbarShownAt))")
            if let after = createAfterDialog {
                print(after ? "create started after dialog dismissed" : "create started inside the dialog's dismissal")
            } else if objections {
                print("create never started after the dialog")
            }
            print(settle)
            print(input)
            print(String(format: "after:  the main thread answered within %.1f ms (worst) and %.1f ms (p95) in the second after", after.worst, after.p95))
            print("work during flight: " + (counted.isEmpty ? "none counted" : counted.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ")))
            if let record { print("recorded: \(record)") }
            if lostClicks > 0 { fail(1, "S5 failed: \(lostClicks) click(s) on Board after the close settled did not open the board") }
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
        // A click that does not open the board within 250 ms counts as lost; the probe asks again to report how many, then fails S5.
        var lost = 0
        while screen() != .board {
            guard lost < 20 else { fail(1, "20 clicks on Board did not open the board (key=\(window.isKeyWindow) active=\(NSApp.isActive))") }
            let before = clicks.count
            ask("click", at: boardRow(content))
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
        lostClicks = lost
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
