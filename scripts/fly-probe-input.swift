// Runs `--fly-probe` with real input for S5 of CF-335: after Create, a real click on Board and real wheel events on the board.
//   swift scripts/fly-probe-input.swift "<Cherry Flow.app>/Contents/MacOS/CherryFlow" 24 [--fly-probe-record <file.mov>] ...
// It starts the probe on the sample board, waits for its `fly-probe: click x y` and `fly-probe: scroll x y` lines, and sends a
// click and ten wheel events there through the window server, as a mouse would. The pointer is put back where it was.
// Needs the Accessibility permission for the terminal that runs it (System Settings › Privacy & Security › Accessibility).
import ApplicationServices
import Foundation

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

var pending = ""
while true {
    let data = out.fileHandleForReading.availableData
    if data.isEmpty { break } // the probe has quit
    pending += String(decoding: data, as: UTF8.self)
    while let end = pending.firstIndex(of: "\n") {
        let line = pending[..<end]
        pending = String(pending[pending.index(after: end)...])
        print(line); fflush(stdout)
        if line.hasPrefix("fly-probe: click"), let p = point(line) {
            post(CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: p, mouseButton: .left))
            usleep(50_000)
            post(CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: p, mouseButton: .left))
            usleep(30_000)
            post(CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: p, mouseButton: .left))
        } else if line.hasPrefix("fly-probe: scroll"), let p = point(line) {
            post(CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: p, mouseButton: .left))
            usleep(50_000)
            for _ in 0..<10 {
                let e = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: -40, wheel2: 0, wheel3: 0)
                e?.location = p
                post(e)
                usleep(40_000)
            }
            post(CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: home, mouseButton: .left))
        }
    }
}
probe.waitUntilExit()
post(CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: home, mouseButton: .left))
exit(probe.terminationStatus)
