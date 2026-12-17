import Foundation
import Testing

// CF-378: scripts/release.sh tests, checks, builds, zips and verifies the app, prints SHA-256, notes and architecture,
// and publishes nothing. Each test runs the real script inside a throwaway git repo, with a fake check-private.sh in
// that repo and a fake build-app.sh named by CHERRY_FLOW_BUILD_APP, so no real build, test run or word list is needed.

private let repoRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
private let releaseScript = repoRoot.appendingPathComponent("scripts/release.sh")

@Suite struct ReleaseScriptTests {
    @Test("release.sh has no gh release call")
    func noGhRelease() throws {
        let text = try String(contentsOf: releaseScript, encoding: .utf8)
        #expect(!text.contains("gh release"))
        #expect(!text.lowercased().contains("openbot"))
    }

    #if os(macOS)
    @Test("release.sh never publishes")
    func neverPublishes() throws {
        let rig = try Rig()
        let r = try rig.release()
        #expect(r.code == 0, "\(r.output)")
        let log = (try? String(contentsOf: rig.ghLog, encoding: .utf8)) ?? ""
        #expect(!log.contains("release"))
        #expect(FileManager.default.fileExists(atPath: rig.dest.appendingPathComponent("Cherry-Flow-9.9.9.zip").path))
    }

    @Test("a full run prints SHA-256, notes since the last tag and the architecture")
    func fullRunPrints() throws {
        let rig = try Rig(tag: true)
        let r = try rig.release()
        #expect(r.code == 0, "\(r.output)")
        let zip = rig.dest.appendingPathComponent("Cherry-Flow-9.9.9.zip")
        let sum = try rig.sh("shasum -a 256 \"\(zip.path)\" | cut -d' ' -f1").output.trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(sum.count == 64)
        #expect(r.output.contains("SHA-256: \(sum)"))
        #expect(r.output.contains("Architecture: arm64"))
        #expect(r.output.contains("- fix: second change"))
        #expect(!r.output.contains("- feat: first change"))
        #expect(r.output.contains("codesign --verify --deep --strict passed"))
    }

    @Test("with no tag the notes start at the first commit")
    func notesWithoutTag() throws {
        let rig = try Rig(tag: false)
        let r = try rig.release()
        #expect(r.code == 0, "\(r.output)")
        #expect(r.output.contains("- feat: first change"))
        #expect(r.output.contains("- fix: second change"))
    }

    @Test("a failing build stops the release with a non-zero exit")
    func failingBuild() throws {
        let rig = try Rig()
        let r = try rig.release(env: ["FAKE_BUILD_EXIT": "1"])
        #expect(r.code != 0)
        #expect(!FileManager.default.fileExists(atPath: rig.dest.appendingPathComponent("Cherry-Flow-9.9.9.zip").path))
    }

    @Test("a failing private-word check stops the release before the build")
    func failingCheckPrivate() throws {
        let rig = try Rig()
        let r = try rig.release(env: ["FAKE_CHECK_EXIT": "1"])
        #expect(r.code != 0)
        #expect(!FileManager.default.fileExists(atPath: rig.buildMarker.path))
    }

    @Test("a binary that is not exactly arm64 fails the release")
    func wrongArchitecture() throws {
        let rig = try Rig()
        let r = try rig.release(env: ["FAKE_ARCH": "x86_64"])
        #expect(r.code != 0)
        #expect(r.output.contains("x86_64"))
        #expect(!FileManager.default.fileExists(atPath: rig.dest.appendingPathComponent("Cherry-Flow-9.9.9.zip").path))
    }

    @Test("a broken signature in the zip fails the release")
    func brokenSignature() throws {
        let rig = try Rig()
        let r = try rig.release(env: ["FAKE_BREAK_SEAL": "1"])
        #expect(r.code != 0)
    }

    @Test("an unknown option exits 2")
    func unknownOption() throws {
        let rig = try Rig()
        let r = try rig.release(args: ["--publish"])
        #expect(r.code == 2)
    }
    #endif
}

#if os(macOS)
/// A throwaway repo holding a copy of scripts/release.sh, a fake check-private.sh, a fake build-app.sh and a fake gh on PATH.
private struct Rig {
    let root: URL
    var repo: URL { root.appendingPathComponent("repo") }
    var fakes: URL { root.appendingPathComponent("fakes") }
    var dest: URL { root.appendingPathComponent("out") }
    var ghLog: URL { root.appendingPathComponent("gh.log") }
    var buildMarker: URL { root.appendingPathComponent("build-called") }

    init(tag: Bool = true) throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("release-\(UUID().uuidString)")
        let fm = FileManager.default
        try fm.createDirectory(at: repo.appendingPathComponent("scripts"), withIntermediateDirectories: true)
        try fm.createDirectory(at: fakes.appendingPathComponent("path"), withIntermediateDirectories: true)
        try fm.copyItem(at: releaseScript, to: repo.appendingPathComponent("scripts/release.sh"))
        try "9.9.9\n".write(to: repo.appendingPathComponent("VERSION"), atomically: true, encoding: .utf8)
        try write("scripts/check-private.sh", in: repo, """
        #!/usr/bin/env bash
        echo "fake check-private"
        exit "${FAKE_CHECK_EXIT:-0}"
        """)
        try write("build-app.sh", in: fakes, """
        #!/usr/bin/env bash
        # Fake build-app.sh: a tiny app with the three binaries, signed ad hoc like the real one.
        set -euo pipefail
        touch "\(buildMarker.path)"
        [ "${FAKE_BUILD_EXIT:-0}" = 0 ] || { echo "fake build failed"; exit "$FAKE_BUILD_EXIT"; }
        [ "$1" = --dest ] || exit 3
        DEST="$2"
        APP="$DEST/Cherry Flow.app"
        rm -rf "$APP"; mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
        echo 'int main(void){return 0;}' > "$DEST/m.c"
        cc -arch "${FAKE_ARCH:-arm64}" -o "$DEST/m" "$DEST/m.c"
        for b in CherryFlow cherry-flow cherry-agent; do cp "$DEST/m" "$APP/Contents/MacOS/$b"; done
        rm "$DEST/m" "$DEST/m.c"
        printf '%s' '<?xml version="1.0" encoding="UTF-8"?><!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd"><plist version="1.0"><dict><key>CFBundleIdentifier</key><string>app.cherryflow.test</string><key>CFBundleExecutable</key><string>CherryFlow</string><key>CFBundlePackageType</key><string>APPL</string></dict></plist>' > "$APP/Contents/Info.plist"
        codesign --force --sign - "$APP/Contents/MacOS/cherry-flow"
        codesign --force --sign - "$APP/Contents/MacOS/cherry-agent"
        codesign --force --sign - "$APP"
        # A file added after signing breaks the seal.
        [ "${FAKE_BREAK_SEAL:-0}" = 0 ] || echo extra > "$APP/Contents/Resources/extra.txt"
        echo "Built Cherry Flow.app in $DEST"
        """)
        try write("path/gh", in: fakes, """
        #!/usr/bin/env bash
        echo "$*" >> "\(ghLog.path)"
        for a in "$@"; do [ "$a" = release ] && exit 1; done
        exit 0
        """)
        let git = "git -c user.name=Test -c user.email=test@example.invalid -c commit.gpgsign=false -c tag.gpgsign=false"
        var setup = "cd \"\(repo.path)\" && git init -q && \(git) add -A && \(git) commit -q -m 'feat: first change'"
        if tag { setup += " && \(git) tag v9.9.8" }
        setup += " && echo x > other.txt && \(git) add other.txt && \(git) commit -q -m 'fix: second change'"
        let r = try sh(setup)
        guard r.code == 0 else { throw RigError.setup(r.output) }
    }

    private func write(_ name: String, in folder: URL, _ text: String) throws {
        let url = folder.appendingPathComponent(name)
        try (text + "\n").write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    /// Runs the copied release.sh with --skip-tests, the fake build-app.sh and the fake gh first on PATH.
    func release(args: [String]? = nil, env: [String: String] = [:]) throws -> (code: Int32, output: String) {
        var e = ProcessInfo.processInfo.environment
        e["CHERRY_FLOW_BUILD_APP"] = fakes.appendingPathComponent("build-app.sh").path
        e["PATH"] = fakes.appendingPathComponent("path").path + ":" + (e["PATH"] ?? "/usr/bin:/bin")
        for (k, v) in env { e[k] = v }
        let a = args ?? ["--skip-tests", "--dest", dest.path]
        return try run(["bash", repo.appendingPathComponent("scripts/release.sh").path] + a, env: e)
    }

    func sh(_ command: String) throws -> (code: Int32, output: String) {
        try run(["bash", "-c", command], env: ProcessInfo.processInfo.environment)
    }

    private func run(_ args: [String], env: [String: String]) throws -> (code: Int32, output: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        p.arguments = args
        p.environment = env
        p.currentDirectoryURL = root
        let out = Pipe()
        p.standardOutput = out
        p.standardError = out
        try p.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: data, as: UTF8.self))
    }
}

private enum RigError: Error { case setup(String) }
#endif
