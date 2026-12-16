// Runs `--fly-probe` with real input for S5 of CF-335: after Create, a real click on Board and real wheel events on the board.
//   swift scripts/fly-probe-input.swift "<Cherry Flow.app>/Contents/MacOS/CherryFlow" 24 [--fly-probe-record <file.mov>] ...
// It starts the probe on the sample board, waits for its `fly-probe: click x y` and `fly-probe: scroll x y` lines, and sends a
// click and ten wheel events there through the window server, as a mouse would. The pointer is put back where it was.
// Each event is stamped right before it is posted, on the host clock the probe also uses (CACurrentMediaTime, from
// mach_absolute_time), and the probe stamps when the flow closed, when the board was on screen and when it moved, so the
// S5 line times dispatch to response.
// Needs the Accessibility permission for the terminal that runs it (System Settings › Privacy & Security › Accessibility).
import ApplicationServices
import Foundation
import QuartzCore

let args = CommandLine.arguments
guard args.count >= 3 else {
    FileHandle.standardError.write(Data("usage: swift scripts/fly-probe-input.swift <CherryFlow binary> <cards> [more probe flags]\n".utf8))
    exit(2)
}
guard AXIsProcessTrusted() else {
    FileHandle.standardError.write(Data("fly-probe-input: this terminal needs the Accessibility permission to send a click and wheel events\n".utf8))
    exit(2)
}

let probe = Process()
probe.executableURL = URL(fileURLWithPath: args[1])
probe.arguments = ["--sample", "--fly-probe", args[2], "--fly-probe-input"] + args.dropFirst(3)
let out = Pipe()
probe.standardOutput = out
try probe.run()

let home = CGEvent(source: nil)?.location ?? .zero
func post(_ e: CGEvent?) { e?.post(tap: .cghidEventTap) }
func point(_ line: Substring) -> CGPoint? {
    let parts = line.split(separator: " ")
    guard parts.count == 4, let x = Double(parts[2]), let y = Double(parts[3]) else { return nil }
    return CGPoint(x: x, y: y)
}

func stamp(_ line: Substring) -> Double? { line.split(separator: " ").last.flatMap { Double($0) } }
var closed: Double?, clicksSent: [Double] = [], board: Double?, wheelSent: Double?, moved: Double?
var pending = ""
while true {
    let data = out.fileHandleForReading.availableData
    if data.isEmpty { break } // the probe has quit
    pending += String(decoding: data, as: UTF8.self)
    while let end = pending.firstIndex(of: "\n") {
        let line = pending[..<end]
        pending = String(pending[pending.index(after: end)...])
        print(line); fflush(stdout)
        if line.hasPrefix("fly-probe: closed") { closed = stamp(line) }
        if line.hasPrefix("fly-probe: board") { board = stamp(line) }
        if line.hasPrefix("fly-probe: moved") { moved = stamp(line) }
        if line.hasPrefix("fly-probe: click"), let p = point(line) {
            post(CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: p, mouseButton: .left))
            usleep(50_000) // the pointer arrives before it presses, as with a mouse
            let down = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: p, mouseButton: .left)
            clicksSent.append(CACurrentMediaTime())
            print(String(format: "fly-probe-input: click sent %.6f", clicksSent.last!)); fflush(stdout)
            post(down)
            usleep(30_000)
            post(CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: p, mouseButton: .left))
        } else if line.hasPrefix("fly-probe: scroll"), let p = point(line) {
            post(CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: p, mouseButton: .left))
            for i in 0..<10 {
                let e = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: -40, wheel2: 0, wheel3: 0)
                e?.location = p
                if i == 0 {
                    wheelSent = CACurrentMediaTime()
                    print(String(format: "fly-probe-input: first wheel sent %.6f", wheelSent!)); fflush(stdout)
                }
                post(e)
                usleep(40_000)
            }
            post(CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: home, mouseButton: .left))
        }
    }
}
probe.waitUntilExit()
func ms(_ a: Double?, _ b: Double?) -> String { a.flatMap { a in b.map { String(format: "%.1f ms", ($0 - a) * 1000) } } ?? "n/a" }
let lost = clicksSent.dropLast(board == nil ? 0 : 1)
print("S5 from dispatch: flow closed → first click sent \(ms(closed, clicksSent.first)); clicks lost: \(lost.count)\(lost.isEmpty ? "" : " (sent " + lost.map { ms(closed, $0) }.joined(separator: ", ") + " after the flow closed)"); the click that opened the board sent \(ms(closed, board == nil ? nil : clicksSent.last)) after the flow closed; click sent → board on screen \(ms(board == nil ? nil : clicksSent.last, board)); board on screen → first wheel sent \(ms(board, wheelSent)); first wheel sent → board moved on screen \(ms(wheelSent, moved))")
post(CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: home, mouseButton: .left))
exit(probe.terminationStatus)
