import Foundation
import Testing
@testable import CherryCore

// Step 9, part 4: upkeep. Which feature-files folders may go, and the tool check behind Settings ▸ Advanced ▸ Check.

private let day: TimeInterval = 86_400
private func temp(_ n: String) throws -> URL {
    let u = FileManager.default.temporaryDirectory.appendingPathComponent("\(n)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true); return u
}
private func draft(_ id: String, phase: FeaturePhase = .deliverable, touched: Date, archived: Date? = nil) -> FeatureDraft {
    var d = FeatureDraft(id: id, project: "Storefront", description: "Save the cart", at: touched.addingTimeInterval(-day))
    d.phase = phase; d.touchedAt = touched; d.archivedAt = archived
    return d
}
private func folder(_ id: String, daysOld: Double) -> FeatureFilesFolder { FeatureFilesFolder(name: id, modified: noon.addingTimeInterval(-daysOld * day)) }

@Suite struct UpkeepTests {
    @Test("old folders of created drafts and of drafts that are gone are removed; drafts in progress keep theirs") func cleanSelection() {
        let drafts = [draft("created-old", phase: .created, touched: noon.addingTimeInterval(-40 * day)),
                      draft("created-new", phase: .created, touched: noon.addingTimeInterval(-3 * day)),
                      draft("working", phase: .review, touched: noon.addingTimeInterval(-90 * day)),
                      draft("archived", phase: .cards, touched: noon.addingTimeInterval(-60 * day), archived: noon.addingTimeInterval(-40 * day))]
        let folders = [folder("created-old", daysOld: 45), folder("created-new", daysOld: 45), folder("working", daysOld: 90), folder("archived", daysOld: 60),
                       folder("gone-old", daysOld: 31), folder("gone-new", daysOld: 29)]
        #expect(featureFoldersToClean(folders, drafts: drafts, days: 30, now: noon) == ["created-old", "gone-old"])
    }

    @Test("a draft whose id is cut to the folder's name is still found") func folderNames() {
        let drafts = [draft("a/b", touched: noon.addingTimeInterval(-90 * day))]
        #expect(featureFoldersToClean([folder("ab", daysOld: 90)], drafts: drafts, days: 30, now: noon).isEmpty)
    }

    @Test("nothing is removed when the drafts could not all be read, or when the days are under one") func safeties() {
        #expect(featureFoldersToClean([folder("gone", daysOld: 400)], drafts: nil, days: 30, now: noon).isEmpty)
        #expect(featureFoldersToClean([folder("gone", daysOld: 400)], drafts: [], days: 0, now: noon).isEmpty)
        #expect(featureFoldersToClean([folder("gone", daysOld: 400)], drafts: [], days: 1, now: noon) == ["gone"])
    }

    @Test("drafts of every board are read; one unreadable file means none") func allBoards() throws {
        let support = try temp("support")
        var one = FeatureDrafts(); one.save(draft("x", touched: noon))
        var two = FeatureDrafts(); two.save(draft("y", phase: .created, touched: noon))
        try saveFeatureDrafts(one, to: featureDraftsFile(folder: support, board: "Main"))
        try saveFeatureDrafts(two, to: featureDraftsFile(folder: support, board: "Side"))
        try Data("{}".utf8).write(to: support.appendingPathComponent("settings.json"))
        #expect(loadAllFeatureDrafts(in: support)?.map(\.id).sorted() == ["x", "y"])
        // A board's file kept aside as unreadable still holds drafts he may bring back: while one is there, nothing is gone.
        let aside = support.appendingPathComponent("feature-drafts-Old.unreadable-17.json")
        try Data("not json".utf8).write(to: aside)
        #expect(loadAllFeatureDrafts(in: support) == nil)
        try FileManager.default.removeItem(at: aside)
        try Data("{".utf8).write(to: featureDraftsFile(folder: support, board: "Broken"))
        #expect(loadAllFeatureDrafts(in: support) == nil)
        #expect(loadAllFeatureDrafts(in: support.appendingPathComponent("missing")) == nil)
    }

    @Test("the folders under feature-files are listed with their newest change") func listing() throws {
        let support = try temp("support"), base = featureFileFolder(base: support, draft: "d1")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let file = base.appendingPathComponent("brief.pdf")
        try Data("x".utf8).write(to: file)
        try FileManager.default.setAttributes([.modificationDate: noon], ofItemAtPath: file.path)
        try FileManager.default.setAttributes([.modificationDate: noon.addingTimeInterval(-50 * day)], ofItemAtPath: base.path)
        try Data("x".utf8).write(to: support.appendingPathComponent("feature-files/stray.txt")) // not a folder
        let found = featureFilesFolders(base: support)
        #expect(found == [FeatureFilesFolder(name: "d1", modified: noon)])
        #expect(featureFilesFolders(base: support.appendingPathComponent("none")).isEmpty)
    }

    @Test("a tool runs with a timeout; one that hangs is stopped") func runs() {
        let ok = runTool("/bin/sh", ["-c", "echo tool 1.2.3; echo oops >&2"], timeout: 5)
        #expect(ok?.status == 0 && ok?.out == "tool 1.2.3\n" && ok?.err == "oops\n")
        let start = Date()
        #expect(runTool("/bin/sh", ["-c", "sleep 5"], timeout: 0.3) == nil)
        #expect(Date().timeIntervalSince(start) < 3)
        #expect(runTool("/no/such/tool", [], timeout: 1)?.status == 127)
    }

    @Test("versions are read from what tools print") func versions() {
        #expect(firstVersion("git version 2.47.1 (Apple Git-154)") == "2.47.1")
        #expect(firstVersion("v22.11.0\n") == "22.11.0")
        #expect(firstVersion("gh version 2.63.0 (2024-11-27)\nhttps://github.com/cli/cli") == "2.63.0")
        #expect(firstVersion("graphify 0.9.129") == "0.9.129")
        #expect(firstVersion("no numbers") == nil)
    }

    @Test("a report is the version, or what is wrong in plain words") func reports() {
        func r(_ status: Int32, _ out: String, _ err: String = "") -> CommandResult { CommandResult(status: status, out: out, err: err) }
        #expect(toolReport("git", r(0, "git version 2.47.1")) == "2.47.1")
        #expect(toolReport("graphify", r(0, "graphify 0.9.129"), expected: graphifyPin) == "0.9.129")
        let old = toolReport("graphify", r(0, "graphify 0.9.120"), expected: graphifyPin)
        #expect(old.hasPrefix("0.9.120 is installed, not 0.9.129") && old.contains("graphifyy[terraform]==0.9.129"))
        #expect(toolReport("node", nil, timeout: 10) == "node did not answer within 10 seconds")
        #expect(toolReport("node", r(1, "", "dyld: Library not loaded\nmore")) == "node failed: dyld: Library not loaded")
        #expect(toolReport("node", r(127, "", "")) == "node could not be started")
        #expect(toolReport("t3ctl", r(0, "Usage: t3ctl <command>")) == "works")
        #expect(ghReport(version: r(0, "gh version 2.63.0 (2024-11-27)"), auth: r(0, "", "✓ Logged in to github.com account someone")) == "2.63.0")
        #expect(ghReport(version: r(0, "gh version 2.63.0"), auth: nil) == "2.63.0, but gh auth status did not answer")
        #expect(ghReport(version: nil, auth: nil) == "gh did not answer within 10 seconds")
    }

    @Test("CF-574 gh sem login aponta para a configuração") func ghNotSignedInPointsToSetup() {
        let version = CommandResult(status: 0, out: "gh version 2.63.0", err: "")
        let auth = CommandResult(status: 1, out: "", err: "You are not logged into any GitHub hosts. To log in, run: gh auth login")
        #expect(ghReport(version: version, auth: auth) == "2.63.0, but not signed in: connect GitHub in Provider setup")
    }

    @Test("tools are looked for where Homebrew and uv put them, and a set path wins") func finding() {
        let dirs = toolSearchDirs(home: "/Users/me", path: "/usr/bin:/bin:/opt/homebrew/bin")
        #expect(dirs == ["/Users/me/Library/Application Support/Cherry Flow/tools/bin", "/Users/me/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"])
        let present: Set<String> = ["/usr/local/bin/graphify", "/Users/me/.local/bin/graphify", "/opt/tools/graphify"]
        #expect(findTool("graphify", configured: nil, dirs: dirs) { present.contains($0) } == "/Users/me/.local/bin/graphify") // ~/.local/bin comes before Homebrew
        #expect(findTool("graphify", configured: "/opt/tools/graphify", dirs: dirs) { present.contains($0) } == "/opt/tools/graphify")
        #expect(findTool("graphify", configured: "  ", dirs: dirs) { present.contains($0) } == "/Users/me/.local/bin/graphify") // blank is unset
        #expect(findTool("graphify", configured: "~/.local/bin/graphify", dirs: dirs, home: "/Users/me") { present.contains($0) } == "/Users/me/.local/bin/graphify")
        #expect(findTool("gh", configured: nil, dirs: dirs) { present.contains($0) } == nil)
    }

    @Test("graphify's pin comes from config.json, else 0.9.129") func pin() {
        #expect(graphifyPin == "0.9.129")
        #expect(graphifyPinned(config: Data(#"{"graphify":{"version":"0.9.140","script":"x"}}"#.utf8)) == "0.9.140")
        #expect(graphifyPinned(config: Data(#"{"t3ctl":"/x"}"#.utf8)) == "0.9.129")
        #expect(graphifyPinned(config: nil) == "0.9.129")
    }

    // Review fixes (R6, R8, R10).

    @Test("an archived draft keeps its folder even once created; the start form's folder is never picked") func archivedAndForm() {
        let a = draft("arch", phase: .created, touched: noon.addingTimeInterval(-60 * day), archived: noon.addingTimeInterval(-40 * day))
        #expect(featureFoldersToClean([folder("arch", daysOld: 60)], drafts: [a], days: 30, now: noon).isEmpty)
        #expect(featureFoldersToClean([folder("FORM-ID", daysOld: 2), folder("gone", daysOld: 2)], drafts: [], days: 1, now: noon, keeping: ["FORM-ID"]) == ["gone"])
        #expect(featureFoldersToClean([folder("x", daysOld: 9_000)], drafts: [], days: Int.max, now: noon).isEmpty)
    }

    @Test("a tool that ignores SIGTERM is killed, with what it started; one that leaves a child holding its output still returns") func stubborn() {
        var start = Date()
        #expect(runTool("/bin/sh", ["-c", "trap '' TERM; sleep 3.37"], timeout: 0.3) == nil)
        #expect(Date().timeIntervalSince(start) < 2.5)
        let left = runTool("/bin/sh", ["-c", "ps -eo args | grep 'sleep 3.37' | grep -v grep || true"], timeout: 2)
        #expect(left?.out == "")
        start = Date()
        let g = runTool("/bin/sh", ["-c", "echo 1.2.3; (sleep 6.41 &) ; exit 0"], timeout: 5)
        #if os(macOS)
        #expect(g?.status == 0 && g?.out == "1.2.3\n")
        #expect(Date().timeIntervalSince(start) < 4)
        #else
        // swift-corelibs-foundation learns of the exit only when every child has closed an inherited descriptor, so here it counts
        // as a timeout; what matters is that it returns and the group is gone.
        _ = g
        #expect(Date().timeIntervalSince(start) < 8)
        #expect(runTool("/bin/sh", ["-c", "ps -eo args | grep 'sleep 6.41' | grep -v grep || true"], timeout: 2)?.out == "")
        #endif
    }
}
