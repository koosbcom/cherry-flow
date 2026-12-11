import Foundation
import CherryCore

// Step 9: Settings storage and the dispatcher overrides file. Owned by the prologue; parts call these.
extension AppModel {
    var settingsFile: URL { AppModel.support.appendingPathComponent("settings.json") }
    var overridesFile: URL { AppModel.support.appendingPathComponent("dispatcher-overrides.json") }

    func loadAppSettings() {
        if let data = try? Data(contentsOf: settingsFile), let saved = try? JSONDecoder().decode(AppSettings.self, from: data) { appSettings = saved }
        if let data = try? Data(contentsOf: AppModel.support.appendingPathComponent("nudges.json")), let saved = try? JSONDecoder().decode(NudgeBook.self, from: data) { nudgeBook = saved }
    }

    /// Saves settings.json and rewrites the overrides file. Problems (from `modelSettingsProblems`) refuse the change.
    @discardableResult func setAppSettings(_ new: AppSettings) -> [String] {
        let problems = modelSettingsProblems(new, projects: step9ByProject, known: modelIDs, businessOf: projectBusiness())
        settingsProblems = problems
        guard problems.isEmpty else { return problems }
        appSettings = new
        guard !sample else { return [] }
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try? FileManager.default.createDirectory(at: AppModel.support, withIntermediateDirectories: true)
        try? enc.encode(new).write(to: settingsFile, options: .atomic)
        writeOverrides()
        return []
    }

    func step9(_ project: String) -> ProjectStep9 { projectSettings(project).step9 ?? ProjectStep9() }
    var step9ByProject: [String: ProjectStep9] { projectBook.projects.compactMapValues(\.step9) }

    @discardableResult func setStep9(_ project: String, _ new: ProjectStep9) -> [String] {
        var projects = step9ByProject; projects[project] = new
        let problems = modelSettingsProblems(appSettings, projects: projects, known: modelIDs, businessOf: projectBusiness())
        settingsProblems = problems
        guard problems.isEmpty else { return problems }
        var s = projectSettings(project); s.step9 = new
        setProjectSettings(project, s)
        writeOverrides()
        return []
    }

    /// Project → the dispatcher business that takes its cards, from config.json's `wip`.
    func projectBusiness() -> (String) -> String? {
        let config = (try? Data(contentsOf: URL(fileURLWithPath: folder).appendingPathComponent("config.json"))).flatMap { dispatcherBusinesses(config: $0) } ?? []
        return { dispatcherBusiness(project: $0, businesses: config) }
    }

    /// dispatcher-overrides.json, written atomically. Only Cherry Flow writes it; the dispatcher reads it (step 9 kit).
    func writeOverrides() {
        guard !sample else { return }
        let config = (try? Data(contentsOf: URL(fileURLWithPath: folder).appendingPathComponent("config.json"))).flatMap { dispatcherBusinesses(config: $0) } ?? []
        // Every known project's folder, so the dispatcher's prompts name the right vault after a move.
        let folders = Dictionary(uniqueKeysWithValues: knownProjects.map { ($0, vaultFolder($0).path) })
        let o = dispatcherOverrides(settings: appSettings, projects: step9ByProject, vaultFolders: folders) { dispatcherBusiness(project: $0, businesses: config) }
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? enc.encode(o) else { return }
        // Every change of this file restarts the dispatcher: write only when the bytes differ.
        if (try? Data(contentsOf: overridesFile)) == data { return }
        try? FileManager.default.createDirectory(at: AppModel.support, withIntermediateDirectories: true)
        try? data.write(to: overridesFile, options: .atomic)
    }

    /// True when the dispatcher's config.json names the overrides file (the step 9 kit is applied). Until then Settings
    /// shows dispatcher settings as saved but not in effect.
    var overridesApplied: Bool {
        struct C: Decodable { var overrides: String? }
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: folder).appendingPathComponent("config.json")),
              let c = try? JSONDecoder().decode(C.self, from: data) else { return false }
        return c.overrides != nil
    }

    func saveNudgeBook() {
        guard !sample else { return }
        try? JSONEncoder().encode(nudgeBook).write(to: AppModel.support.appendingPathComponent("nudges.json"), options: .atomic)
    }

    /// Every tick: nudges and upkeep (part 4).
    func settingsTick() {
        guard !sample else { return }
        checkNudges()
        cleanFeatureFiles()
    }
}
