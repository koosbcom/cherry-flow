import AppKit
import CherryCore
import QuartzCore

/// `--sample --fly-probe 24` (CF-335): times the Create sequence on a planned feature of that many cards. The sample board keeps
/// everything in memory, so nothing is read from or written to a real board. The flow opens on the review, Create runs by
/// itself, the frame times from the pill appearing to the flow closing are printed, then one more second on the screen behind,
/// and the app quits.
@MainActor enum FlyProbe {
    static let cards: Int? = {
        let args = CommandLine.arguments
        guard args.contains("--sample"), let i = args.firstIndex(of: "--fly-probe"), i + 1 < args.count else { return nil }
        return Int(args[i + 1])
    }()
    /// Until the probe has pressed Create once.
    static var pending = cards != nil
    private static var meter: FrameMeter?
    private static var tallies: [String: Int] = [:]

    /// Counts how often a piece of work ran while the cards flew. Does nothing outside the probe.
    static func tally(_ key: String) {
        guard meter != nil else { return }
        tallies[key, default: 0] += 1
    }

    /// The pill is there: the flight starts now.
    static func mark() {
        guard cards != nil, let shown = NSApp.keyWindow?.contentView ?? NSApp.windows.first(where: { $0.isVisible && $0.canBecomeMain })?.contentView else { return }
        tallies = [:]
        meter = FrameMeter(shown)
    }

    /// Names a moment of the flight, so the printed hitches say what they follow.
    static func note(_ name: String) { meter?.note(name) }

    /// Presses Create, waits for the flow to close, then measures one more second and quits.
    static func run(cards: Int, create: () -> Void, closed: @escaping () -> Bool) async {
        try? await Task.sleep(for: .seconds(2)) // the board's own first appearance is over
        create()
        while !closed() { try? await Task.sleep(for: .milliseconds(20)) }
        let flight = meter?.stop()
        let counted = tallies
        meter = nil
        let after = await lateness(for: .seconds(1))
        print("fly-probe cards=\(cards) reduceMotion=\(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)")
        if let flight { print("flight: " + flight.line); if CommandLine.arguments.contains("--fly-probe-timeline") { print(flight.timeline) } }
        print(String(format: "after:  the main thread answered within %.1f ms (worst) and %.1f ms (p95) in the second after the flow closed", after.worst, after.p95))
        print("work during flight: " + (counted.isEmpty ? "none counted" : counted.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ")))
        exit(0)
    }
}

/// How late the main thread answers a 10 ms timer, over `span`: a click or a scroll waits as long.
@MainActor private func lateness(for span: Duration) async -> (worst: Double, p95: Double) {
    let clock = ContinuousClock(), end = clock.now + span
    var late: [Double] = []
    while clock.now < end {
        let start = clock.now
        try? await Task.sleep(for: .milliseconds(10))
        let took = clock.now - start
        late.append(max(0, Double(took.components.attoseconds) / 1e15 + Double(took.components.seconds) * 1000 - 10))
    }
    let sorted = late.sorted()
    return (sorted.last ?? 0, sorted.isEmpty ? 0 : sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.95))])
}

/// Frame times from the window's display link: a frame the main thread could not serve shows as a longer gap.
@MainActor final class FrameMeter: NSObject {
    struct Report {
        var frames: Int, seconds: Double, hz: Double, dropped: Int, hitches: Int, worstMs: Double, p95Ms: Double
        /// Each hitch and each named moment, in ms from the start.
        var timeline = ""
        var line: String {
            String(format: "%d frames in %.2f s at %.0f Hz, %d dropped (%.0f%%), %d hitches over 1.5 frames, worst %.1f ms, p95 %.1f ms",
                   frames, seconds, hz, dropped, frames + dropped > 0 ? 100 * Double(dropped) / Double(frames + dropped) : 0, hitches, worstMs, p95Ms)
        }
    }
    private var link: CADisplayLink?
    private var stamps: [CFTimeInterval] = []
    private var nominal: CFTimeInterval = 1.0 / 60
    private var notes: [(String, CFTimeInterval)] = []
    private let began = CACurrentMediaTime()

    func note(_ name: String) { notes.append((name, CACurrentMediaTime())) }

    init(_ view: NSView?) {
        super.init()
        link = view?.displayLink(target: self, selector: #selector(tick(_:)))
        link?.add(to: .main, forMode: .common)
    }

    @objc private func tick(_ link: CADisplayLink) {
        stamps.append(link.timestamp)
        if link.duration > 0 { nominal = link.duration }
    }

    func stop() -> Report {
        link?.invalidate(); link = nil
        let gaps = zip(stamps.dropFirst(), stamps).map { $0 - $1 }.filter { $0 > 0 }
        let dropped = gaps.reduce(0) { $0 + max(0, Int(($1 / nominal).rounded()) - 1) }
        let sorted = gaps.sorted()
        let p95 = sorted.isEmpty ? 0 : sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.95))]
        var events = notes.map { (at: $0.1, text: $0.0) }
        for (end, gap) in zip(stamps.dropFirst(), gaps) where gap > nominal * 1.5 { events.append((end, String(format: "hitch %.0f ms", gap * 1000))) }
        let timeline = events.sorted { $0.at < $1.at }.map { String(format: "  %6.0f ms  %@", ($0.at - began) * 1000, $0.text) }.joined(separator: "\n")
        return Report(frames: gaps.count, seconds: (stamps.last ?? 0) - (stamps.first ?? 0), hz: 1 / nominal, dropped: dropped,
                      hitches: gaps.filter { $0 > nominal * 1.5 }.count, worstMs: (sorted.last ?? 0) * 1000, p95Ms: p95 * 1000, timeline: timeline)
    }
}
