import Foundation
import Testing
@testable import CherryCore

@Suite struct FirstRunTests {
    private func tempFolder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("first-run-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func state(_ step: FirstRunStep) -> FirstRunState {
        FirstRunState(step: step, idea: "Like a ride app, but for horses", kind: .phone, startedAt: ago(10), updatedAt: noon)
    }

    // MARK: persistence

    @Test("S3 grava e relê cada passo") func savesAndReadsEachStep() throws {
        let folder = try tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let saved = state(.look)
        try FirstRunStore(folder: folder).save(saved)

        let read = FirstRunStore(folder: folder).load()
        #expect(read == saved)
        #expect(read?.step == .look)
        #expect(read?.idea == "Like a ride app, but for horses")
        #expect(read?.kind == .phone)
        #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent("first-run/state.json").path))
    }

    @Test("S3 every step round-trips, and the last save wins") func everyStepRoundTrips() throws {
        let folder = try tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = FirstRunStore(folder: folder)
        for step in FirstRunStep.allCases {
            var s = state(step)
            s.look = "sunny"
            s.provider = AgentProvider.codex.rawValue
            try store.save(s)
            #expect(FirstRunStore(folder: folder).load() == s)
        }
    }

    @Test("no state.json loads as nil") func missingFileIsNil() throws {
        let folder = try tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(FirstRunStore(folder: folder).load() == nil)
    }

    @Test("a corrupted state.json loads as nil") func corruptedFileIsNil() throws {
        let folder = try tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let dir = folder.appendingPathComponent("first-run")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("{ not json".utf8).write(to: dir.appendingPathComponent("state.json"))
        #expect(FirstRunStore(folder: folder).load() == nil)
    }

    @Test("repo and repoCreatedByUs survive a new store") func repoRoundTrips() throws {
        let folder = try tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        var s = state(.preview)
        s.repo = "someone/horse-rides"
        s.repoCreatedByUs = true
        try FirstRunStore(folder: folder).save(s)

        let read = FirstRunStore(folder: folder).load()
        #expect(read?.repo == "someone/horse-rides")
        #expect(read?.repoCreatedByUs == true)
        #expect(read == s)
    }

    @Test("a state.json without the newer fields still loads") func olderFileLoads() throws {
        let folder = try tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let dir = folder.appendingPathComponent("first-run")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let old = #"{"step":"kind","idea":"Like a ride app, but for horses","startedAt":0,"updatedAt":0}"#
        try Data(old.utf8).write(to: dir.appendingPathComponent("state.json"))

        let read = try #require(FirstRunStore(folder: folder).load())
        #expect(read.step == .kind)
        #expect(read.idea == "Like a ride app, but for horses")
        #expect(read.kind == nil)
        #expect(read.look == nil)
        #expect(read.provider == nil)
        #expect(read.repo == nil)
        #expect(read.repoCreatedByUs == false)
    }

    @Test("clear removes the saved state") func clearRemovesState() throws {
        let folder = try tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = FirstRunStore(folder: folder)
        try store.save(state(.ai))
        store.clear()
        #expect(store.load() == nil)
        store.clear()
    }

    // MARK: firstRunLaunch

    @Test("--first-run opens at .idea with no state") func flagWithoutState() {
        let launch = firstRunLaunch(arguments: ["CherryFlow", "--first-run"], dispatcherInstalled: true, hasProjects: true, state: nil)
        #expect(launch == .open(.idea))
    }

    @Test("--first-run opens at the saved step") func flagWithState() {
        let launch = firstRunLaunch(arguments: ["CherryFlow", "--first-run"], dispatcherInstalled: true, hasProjects: true, state: state(.look))
        #expect(launch == .open(.look))
        let atPreview = firstRunLaunch(arguments: ["--first-run"], dispatcherInstalled: false, hasProjects: false, state: state(.preview))
        #expect(atPreview == .open(.preview))
    }

    @Test("S5 a new account with no state opens at .idea") func newAccountOpens() {
        let launch = firstRunLaunch(arguments: ["CherryFlow"], dispatcherInstalled: false, hasProjects: false, state: nil)
        #expect(launch == .open(.idea))
    }

    @Test("S5 a Mac with a dispatcher and no flag shows nothing") func dispatcherNoFlagIsNone() {
        #expect(firstRunLaunch(arguments: ["CherryFlow"], dispatcherInstalled: true, hasProjects: false, state: nil) == .none)
        #expect(firstRunLaunch(arguments: ["CherryFlow"], dispatcherInstalled: true, hasProjects: true, state: nil) == .none)
        #expect(firstRunLaunch(arguments: ["CherryFlow"], dispatcherInstalled: false, hasProjects: true, state: nil) == .none)
    }

    @Test("S3 a state halfway opens at its step on a new Mac") func halfwayWithoutDispatcher() {
        for step in [FirstRunStep.idea, .kind, .look, .ai, .generating] {
            let launch = firstRunLaunch(arguments: ["CherryFlow"], dispatcherInstalled: false, hasProjects: false, state: state(step))
            #expect(launch == .open(step))
        }
    }

    @Test("S3 a state halfway shows 'Continue your idea' with a dispatcher") func halfwayWithDispatcher() {
        let launch = firstRunLaunch(arguments: ["CherryFlow"], dispatcherInstalled: true, hasProjects: true, state: state(.ai))
        #expect(launch == .overviewContinue)
        let noProjects = firstRunLaunch(arguments: ["CherryFlow"], dispatcherInstalled: true, hasProjects: false, state: state(.kind))
        #expect(noProjects == .overviewContinue)
        // Projects but no dispatcher is not a new Mac either: offer to continue, don't take over the window.
        let projectsOnly = firstRunLaunch(arguments: ["CherryFlow"], dispatcherInstalled: false, hasProjects: true, state: state(.look))
        #expect(projectsOnly == .overviewContinue)
    }

    @Test("S2 a state at .preview opens from 'Your idea'") func previewGoesToOverview() {
        #expect(firstRunLaunch(arguments: ["CherryFlow"], dispatcherInstalled: false, hasProjects: false, state: state(.preview)) == .overviewIdea)
        #expect(firstRunLaunch(arguments: ["CherryFlow"], dispatcherInstalled: true, hasProjects: true, state: state(.preview)) == .overviewIdea)
    }

    // MARK: canBuildForReal

    @Test("S5 canBuildForReal needs a dispatcher") func buildForRealNeedsDispatcher() {
        #expect(canBuildForReal(dispatcherInstalled: false) == false)
        #expect(canBuildForReal(dispatcherInstalled: true) == true)
    }

    // MARK: technicalWords

    @Test("technicalWords finds technical words") func findsTechnicalWords() {
        #expect(technicalWords(in: "Abra o Terminal") == ["Terminal"])
        #expect(technicalWords(in: "gh auth login") == ["gh"])
        #expect(technicalWords(in: "Como Uber, mas para cavalos").isEmpty)
    }

    @Test("technicalWords ignores case, matches whole words and phrases") func technicalWordsWholeWords() {
        #expect(technicalWords(in: "open the TERMINAL") == ["Terminal"])
        #expect(technicalWords(in: "Digite: GIT status") == ["git"])
        #expect(technicalWords(in: "GitHub, digital, cardápio, prato").isEmpty)
        #expect(technicalWords(in: "Open a Pull Request with Claude Code") == ["pull request", "claude code"])
        #expect(technicalWords(in: "run it with --verbose") == ["--"])
        #expect(technicalWords(in: "Uma ideia — duas telas").isEmpty)
    }

    @Test("technicalWordsInCatalog checks en and pt-BR values") func catalogScan() {
        let catalog = """
        {
          "sourceLanguage" : "en",
          "strings" : {
            "Describe your idea" : {
              "localizations" : {
                "pt-BR" : { "stringUnit" : { "state" : "translated", "value" : "Descreva sua ideia" } }
              }
            },
            "Open the Terminal" : {
              "localizations" : {
                "pt-BR" : { "stringUnit" : { "state" : "translated", "value" : "Abra o Terminal" } }
              }
            },
            "Pick a look" : {
              "localizations" : {
                "en" : { "stringUnit" : { "state" : "translated", "value" : "Pick a look" } },
                "pt-BR" : { "stringUnit" : { "state" : "translated", "value" : "Escolha um visual com HTML" } }
              }
            }
          },
          "version" : "1.0"
        }
        """
        let found = technicalWordsInCatalog(Data(catalog.utf8))
        #expect(found == ["Open the Terminal": ["Terminal"], "Pick a look": ["HTML"]])
        #expect(technicalWordsInCatalog(Data("nope".utf8)).isEmpty)
    }
}
