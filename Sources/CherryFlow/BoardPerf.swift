import CherryCore
import SwiftUI

// The collector uses the real AX buttons and reads identities on the resulting views.
enum BoardPerf {
    private static let mode = ProcessInfo.processInfo.environment["CHERRY_BOARD_PERF_MODE"]
    static let active = mode == "sample" || mode == "large"

    static var sample: Bool { mode == "sample" }

    static func prepare() {
        guard active else { return }
        let env = ProcessInfo.processInfo.environment
        guard let home = env["CHERRY_BOARD_PERF_HOME"],
              sameFolder(home, FileManager.default.homeDirectoryForCurrentUser),
              sameFolder(home, URL(fileURLWithPath: NSHomeDirectory())),
              Bundle.main.bundleIdentifier?.hasPrefix("app.cherryflow.board-perf.") == true,
              FileManager.default.fileExists(atPath: home + "/board-perf-fixture") else { exit(78) }
        #if DEBUG
        let configuration = "debug"
        #else
        let configuration = "release"
        #endif
        record("launch \(getpid()) \(configuration)")
        if env["CHERRY_BOARD_PERF_PROFILE"] == "YES" {
            // Instruments attaches before SwiftUI creates the scene or the model reads any data.
            let gate = home + "/profile-release"
            let deadline = DispatchTime.now().uptimeNanoseconds + 60_000_000_000
            while !FileManager.default.fileExists(atPath: gate) {
                guard DispatchTime.now().uptimeNanoseconds < deadline else { exit(78) }
                Thread.sleep(forTimeInterval: 0.01)
            }
        }
    }

    @MainActor static func showWindow() {
        DispatchQueue.main.async {
            guard let window = NSApp.windows.first(where: \.canBecomeMain), let screen = NSScreen.main else { return }
            let area = screen.visibleFrame
            let size = NSSize(width: 1440, height: 900)
            let frame = NSRect(x: area.midX - size.width / 2, y: area.midY - size.height / 2,
                               width: size.width, height: size.height)
            window.setFrame(frame, display: true)
            window.makeKeyAndOrderFront(nil)
            record("window")
        }
    }

    private static func sameFolder(_ path: String, _ url: URL) -> Bool {
        URL(fileURLWithPath: path, isDirectory: true).resolvingSymlinksInPath().path == url.resolvingSymlinksInPath().path
    }

    static func record(_ event: String) {
        guard active else { return }
        let line = "\(DispatchTime.now().uptimeNanoseconds) \(event)\n"
        FileHandle.standardOutput.write(Data(line.utf8))
    }
}

extension View {
    @ViewBuilder func boardPerfID(_ id: @autoclosure () -> String) -> some View {
        if BoardPerf.active { accessibilityIdentifier(id()) } else { self }
    }
}
