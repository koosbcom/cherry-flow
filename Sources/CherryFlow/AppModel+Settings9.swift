import Foundation
import CherryCore

// Step 9: Settings storage and the dispatcher overrides file. Owned by the prologue; parts call these.
extension AppModel {
    var settingsFile: URL { AppModel.support.appendingPathComponent("settings.json") }
    var overridesFile: URL { AppModel.support.appendingPathComponent("dispatcher-overrides.json") }

    func loadAppSettings() {
        if let data = try? Data(contentsOf: settingsFile) {
            if let saved = try? JSONDecoder().decode(AppSettings.self, from: data) { appSettings = saved }
            else { settingsFileProblem = keptAside(settingsFile) }
        }
        if let data = try? Data(contentsOf: AppModel.support.appendingPathComponent("nudges.json")), let saved = try? JSONDecoder().decode(NudgeBook.self, from: data) { nudgeBook = saved }
    }

    /// Saves settings.json and rewrites the overrides file. Problems (from `modelSettingsProblems`) refuse the change.
    @discardableResult func setAppSettings(_ new: AppSettings) -> [String] {
        let problems = modelSettingsProblems(new, projects: step9ByProject, known: modelIDs, businessOf: projectBusiness(), configPicks: configPicks())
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
        let problems = modelSettingsProblems(appSettings, projects: projects, known: modelIDs, businessOf: projectBusiness(), configPicks: configPicks())
        settingsProblems = problems
        guard problems.isEmpty else { return problems }
        var s = projectSettings(project); s.step9 = new
        setProjectSettings(project, s)
        writeOverrides()
        return []
    }

    /// Project → the dispatcher business that takes its cards: the one kept at a rename, else from config.json's `wip`.
    func projectBusiness() -> (String) -> String? {
        let config = (try? Data(contentsOf: URL(fileURLWithPath: folder).appendingPathComponent("config.json"))).flatMap { dispatcherBusinesses(config: $0) } ?? []
        return projectBusiness(config: config)
    }

    func projectBusiness(config: Set<String>) -> (String) -> String? {
        let kept = step9ByProject.compactMapValues(\.business).filter { config.contains($0.value.lowercased()) }
        // Step 10: a project still building the business Add project… added.
        let added = step9ByProject.compactMapValues { $0.added?.building == true ? addedBusinessName($0.added?.business ?? "") : nil }
        return { kept[$0].map { $0.lowercased() } ?? dispatcherBusiness(project: $0, businesses: config) ?? added[$0] }
    }

    /// config.json's own builder, verifier and decider per repo: the layer under every Settings pick, so a clash with
    /// them is refused here rather than dropped by the dispatcher. A repo without a decider has no "decider" key.
    func configPicks() -> [String: [String: ModelPick]] {
        struct P: Decodable { var provider: String; var model: String; var effort: String? }
        struct R: Decodable { var builder: P?; var verifier: P?; var decider: P? }
        struct C: Decodable { var repos: [String: R]? }
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: folder).appendingPathComponent("config.json")),
              let c = try? JSONDecoder().decode(C.self, from: data) else { return [:] }
        func pick(_ p: P?) -> ModelPick? { p.map { ModelPick(provider: $0.provider, model: $0.model, effort: $0.effort.flatMap(Effort.init(rawValue:))) } }
        return (c.repos ?? [:]).mapValues { r in
            var roles: [String: ModelPick] = [:]
            roles["builder"] = pick(r.builder); roles["verifier"] = pick(r.verifier); roles["decider"] = pick(r.decider)
            return roles
        }
    }

    /// A settings file that no longer decodes is kept beside itself, never overwritten. Returns what Settings shows.
    func keptAside(_ file: URL) -> String {
        let aside = file.deletingPathExtension().appendingPathExtension("unreadable-\(Int(Date().timeIntervalSince1970)).json")
        guard !sample, (try? FileManager.default.moveItem(at: file, to: aside)) != nil else {
            return String(localized: "\(file.lastPathComponent) could not be read; Cherry Flow uses defaults until it can.", table: "Settings", bundle: .cherry)
        }
        return String(localized: "\(file.lastPathComponent) could not be read, so Cherry Flow kept it as \(aside.lastPathComponent) and uses defaults. Your next change starts a new file; copy values back from the kept one if you need them.", table: "Settings", bundle: .cherry)
    }

    /// After a project is renamed: its step 8 and 9 settings and its paused vault follow the new name, and the
    /// dispatcher business it fed stays named, since CherryAgent keeps the business in the titles.
    func moveProjectSettings(from: String, to: String) {
        guard let old = projectBook.projects[from] else { return }
        var moved = old
        var s = moved.step9 ?? ProjectStep9()
        if s.business == nil { s.business = projectBusiness()(from) }
        // The vault is not renamed (its marker, repo and journal name the old project): as before step 9, the new name gets
        // its own vault and the old one stays untouched in its folder. A vault-only rename is a later step.
        if let path = s.vaultPath, path == vaultFolder(from).path { s.vaultPath = nil }
        moved.step9 = s
        removeProjectSettings(from)
        setProjectSettings(to, moved)
        if appSettings.vaultSync.paused.remove(from) != nil {
            var a = appSettings; a.vaultSync.paused.insert(to)
            _ = setAppSettings(a)
        }
        writeOverrides()
    }

    /// dispatcher-overrides.json, written atomically. Only Cherry Flow writes it; the dispatcher reads it (step 9 kit).
    func writeOverrides() { try? persistOverrides() }

    func persistOverrides() throws {
        guard !sample else { return }
        // Every known project's folder, so the dispatcher's prompts name the right vault after a move.
        let folders = Dictionary(uniqueKeysWithValues: knownProjects.map { ($0, vaultFolder($0).path) })
        let businessOf = projectBusiness(), served = configPicks()
        var settings = appSettings
        if !served.isEmpty { settings.repos = settings.repos.filter { served[$0.key] != nil } } // repos config.json no longer serves stay in settings.json only
        let configData = try? Data(contentsOf: URL(fileURLWithPath: folder).appendingPathComponent("config.json"))
        let o = dispatcherOverridesReadingLocks(settings: settings, projects: step9ByProject, vaultFolders: folders,
                                                configBusinesses: configData.flatMap { dispatcherBusinesses(config: $0) } ?? [],
                                                configRepos: Set(served.keys), configTaken: configTaken(configData),
                                                dispatcherDir: URL(fileURLWithPath: folder)) { businessOf($0) }
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try enc.encode(o)
        // Every change of this file restarts the dispatcher: write only when the bytes differ.
        if (try? Data(contentsOf: overridesFile)) == data { return }
        try FileManager.default.createDirectory(at: AppModel.support, withIntermediateDirectories: true)
        try data.write(to: overridesFile, options: .atomic)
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
        sendPendingRepoRemovalNotices()
        checkNudges()
        cleanFeatureFiles()
    }
}
