import AppKit
import CherryCore
import ServiceManagement
import SwiftUI
import UniformTypeIdentifiers

// Step 9: the Settings window. Toolbar tabs as the HIG asks (General, Models, Projects, Dispatcher, Advanced), each its own size,
// reopening on the last tab. Plain grouped forms, no custom glass. Every change goes through `setAppSettings` or `setStep9`,
// which refuse what is wrong and say why in `settingsProblems`.

enum SettingsTab: String {
    case general, models, projects, dispatcher, advanced
}

/// The keys the window keeps in UserDefaults: the last tab and the project picked in Projects.
enum SettingsKeys {
    static let tab = "settingsTab"
    static let project = "settingsProject"

    /// Puts Settings on a project's page. Opening the window is left to the caller (`SettingsLink` or `openSettings`).
    static func showProject(_ project: String) {
        UserDefaults.standard.set(SettingsTab.projects.rawValue, forKey: tab)
        UserDefaults.standard.set(project, forKey: SettingsKeys.project)
    }
}

struct SettingsView: View {
    @AppStorage(SettingsKeys.tab) private var tab: SettingsTab = .general

    var body: some View {
        TabView(selection: $tab) {
            Tab("General", systemImage: "gearshape", value: SettingsTab.general) { GeneralTab() }
            Tab("Models", systemImage: "cpu", value: SettingsTab.models) { ModelsTab() }
            Tab("Projects", systemImage: "folder", value: SettingsTab.projects) { ProjectsTab() }
            Tab("Dispatcher", systemImage: "arrow.triangle.branch", value: SettingsTab.dispatcher) { DispatcherTab() }
            Tab("Advanced", systemImage: "wrench.and.screwdriver", value: SettingsTab.advanced) { AdvancedTab() }
        }
    }
}

// MARK: - Bindings that save through the model

extension AppModel {
    /// A setting in settings.json. Setting it saves through `setAppSettings`; a refused change leaves the old value.
    fileprivate func setting<T>(_ path: WritableKeyPath<AppSettings, T>) -> Binding<T> {
        Binding(get: { self.appSettings[keyPath: path] }, set: { value in
            var n = self.appSettings
            n[keyPath: path] = value
            self.setAppSettings(n)
        })
    }

    /// A repo's setting. A repo left with nothing set is dropped from the file.
    fileprivate func repoSetting<T>(_ repo: String, _ path: WritableKeyPath<RepoSettings, T>) -> Binding<T> {
        Binding(get: { (self.appSettings.repos[repo] ?? RepoSettings())[keyPath: path] }, set: { value in
            var n = self.appSettings
            var r = n.repos[repo] ?? RepoSettings()
            r[keyPath: path] = value
            n.repos[repo] = r == RepoSettings() ? nil : r
            self.setAppSettings(n)
        })
    }

    /// A project's step 9 setting, saved through `setStep9`.
    fileprivate func projectSetting<T>(_ project: String, _ path: WritableKeyPath<ProjectStep9, T>) -> Binding<T> {
        Binding(get: { self.step9(project)[keyPath: path] }, set: { value in
            var n = self.step9(project)
            n[keyPath: path] = value
            self.setStep9(project, n)
        })
    }
}

/// Minutes after midnight, as a time of day for a `DatePicker`.
private func timeOfDay(_ minutes: Binding<Int>) -> Binding<Date> {
    Binding(get: {
        Calendar.current.date(bySettingHour: minutes.wrappedValue / 60, minute: minutes.wrappedValue % 60, second: 0, of: Date()) ?? Date()
    }, set: { date in
        let c = Calendar.current.dateComponents([.hour, .minute], from: date)
        minutes.wrappedValue = (c.hour ?? 0) * 60 + (c.minute ?? 0)
    })
}

/// A share of quota (0…1) as whole percent.
private func percent(_ share: Binding<Double>) -> Binding<Int> {
    Binding(get: { Int((share.wrappedValue * 100).rounded()) }, set: { share.wrappedValue = Double($0) / 100 })
}

private func hoursText(_ h: Double) -> String { h == h.rounded() ? "\(Int(h)) h" : String(format: "%.1f h", h) }

// MARK: - Shared pieces

/// What the last change could not do, in amber, at the top of a form.
private struct SettingsProblems: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        if !model.settingsProblems.isEmpty {
            Section("Not saved") {
                ForEach(model.settingsProblems, id: \.self) { p in
                    Label(p, systemImage: "exclamationmark.triangle.fill").foregroundStyle(Color.amber).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}

private struct Caption: View {
    let text: String
    var body: some View { Text(text).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
}

/// A text field that saves when he presses Return or leaves it, not on every key (each save rewrites the overrides file).
private struct CommitField: View {
    let title: String
    let value: String
    var prompt: String? = nil
    let commit: (String) -> Void
    @State private var text = ""
    @FocusState private var focused: Bool

    var body: some View {
        TextField(title, text: $text, prompt: prompt.map { Text($0) })
            .focused($focused)
            .onSubmit(save)
            .onAppear { text = value }
            .onChange(of: focused) { _, now in if !now { save() } }
            .onChange(of: value) { _, now in if !focused { text = now } }
            .onDisappear(perform: save)
    }

    private func save() {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if t != value { commit(t) }
    }
}

/// "From config.json" (or another unset line) with a Set button, or a stepper with a button that goes back.
private struct OptionalCount: View {
    let title: String
    let value: Int?
    let range: ClosedRange<Int>
    let start: Int
    var unset = "From config.json"
    var clear = "Use config.json"
    let change: (Int?) -> Void

    var body: some View {
        if let value {
            HStack {
                Stepper(value: Binding(get: { value }, set: { change($0) }), in: range) {
                    LabeledContent(title) { Text("\(value)").monospacedDigit() }
                }
                Button(clear) { change(nil) }.accessibilityLabel("\(title): \(clear)")
            }
        } else {
            LabeledContent(title) {
                HStack {
                    Text(unset).foregroundStyle(.secondary)
                    Button("Set") { change(start) }.accessibilityLabel("Set \(title)")
                }
            }
        }
    }
}

/// config.json / On / Off.
private struct TriState: View {
    let title: String
    @Binding var value: Bool?
    var body: some View {
        Picker(title, selection: $value) {
            Text("config.json").tag(Bool?.none)
            Text("On").tag(Bool?.some(true))
            Text("Off").tag(Bool?.some(false))
        }
        .pickerStyle(.segmented)
    }
}

private func chooseFolder(_ message: String, from: URL? = nil) -> URL? {
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.canCreateDirectories = true
    panel.allowsMultipleSelection = false
    panel.message = message
    panel.prompt = "Choose"
    panel.directoryURL = from
    return panel.runModal() == .OK ? panel.url : nil
}

private func chooseTool(_ message: String) -> URL? {
    let panel = NSOpenPanel()
    panel.canChooseDirectories = false
    panel.canChooseFiles = true
    panel.allowsMultipleSelection = false
    panel.message = message
    panel.prompt = "Choose"
    panel.directoryURL = URL(fileURLWithPath: "/opt/homebrew/bin", isDirectory: true)
    return panel.runModal() == .OK ? panel.url : nil
}

// MARK: - General

private struct GeneralTab: View {
    var body: some View {
        Form {
            SettingsProblems()
            DispatcherFolderSection()
            NotificationsSection()
            NudgesSection()
        }
        .formStyle(.grouped)
        .frame(width: 540, height: 640)
    }
}

private struct DispatcherFolderSection: View {
    @Environment(AppModel.self) private var model
    @State private var choosing = false
    var body: some View {
        Section("Dispatcher folder") {
            Text(model.folder).textSelection(.enabled)
            Button("Choose folder") { choosing = true }
            Caption(text: "Cherry Flow only reads from it, and writes its own dispatcher-overrides.json in Application Support.")
        }
        .fileImporter(isPresented: $choosing, allowedContentTypes: [UTType.folder]) { result in if case .success(let url) = result { model.folder = url.path } }
    }
}

private struct NotificationsSection: View {
    @Environment(AppModel.self) private var model
    @State private var atLogin = SMAppService.mainApp.status == .enabled
    @State private var loginNote: String?

    var body: some View {
        Section("Notifications") {
            Text(model.notificationProblem ?? "Allowed").foregroundStyle(model.notificationProblem == nil ? Color.primary : Color.amber)
            HStack {
                Button("Send a test") { model.testNotification() }
                Button("Open System Settings") { model.open(URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension")!) }
            }
            Caption(text: "New decisions, stuck agents, a dispatcher that stopped and a full disk. They only arrive while Cherry Flow runs.")
            Toggle("Open at login, in the menu bar only", isOn: Binding(get: { atLogin }, set: setLogin)).disabled(model.sample)
            if let loginNote { Text(loginNote).font(.callout).foregroundStyle(Color.amber) }
        }
        .task { await model.checkNotifications(); readLogin() }
    }

    private func setLogin(_ on: Bool) {
        do { if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }; readLogin() }
        catch { readLogin(); loginNote = "macOS did not accept it: \(error.localizedDescription)" }
    }

    private func readLogin() {
        let status = SMAppService.mainApp.status
        atLogin = status == .enabled
        loginNote = status == .requiresApproval ? "Allow Cherry Flow in System Settings, General, Login Items." : nil
    }
}

private struct NudgesSection: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        let n = model.appSettings.nudges
        Section("Nudges") {
            Toggle("Remind me of decisions and approvals that wait", isOn: model.setting(\.nudges.on))
            Group {
                Stepper(value: model.setting(\.nudges.firstAfterHours), in: 1...72, step: 1) {
                    LabeledContent("First after") { Text(hoursText(n.firstAfterHours)).monospacedDigit() }
                }
                Stepper(value: model.setting(\.nudges.repeatHours), in: 1...72, step: 1) {
                    LabeledContent("Then every") { Text(hoursText(n.repeatHours)).monospacedDigit() }
                }
                DatePicker("Quiet from", selection: timeOfDay(model.setting(\.nudges.quietStart)), displayedComponents: .hourAndMinute)
                DatePicker("Quiet until", selection: timeOfDay(model.setting(\.nudges.quietEnd)), displayedComponents: .hourAndMinute)
            }
            .disabled(!n.on)
            Caption(text: "Mac notifications only, while Cherry Flow runs.")
        }
    }
}

// MARK: - Models

private enum Providers {
    static let all = ["claudeAgent", "codex", "antigravity"]
    static let aliases = ["opus", "sonnet", "haiku", "fable"]

    static func name(_ p: String) -> String {
        switch p {
        case "claudeAgent": "Claude"
        case "codex": "Codex"
        case "antigravity": "Antigravity"
        default: p
        }
    }

    /// The model a new pick of this provider starts with.
    static func start(_ provider: String, known: [String: [String]]?) -> String {
        switch provider {
        case "claudeAgent": "sonnet"
        case "codex": known?["codex"]?.first ?? "gpt-6.2-sol"
        case "antigravity": known?["antigravity"]?.first ?? "gemini-4-neon"
        default: known?[provider]?.first ?? ""
        }
    }

    static func suggestions(_ provider: String, known: [String: [String]]?) -> [String] {
        let ids = known?[provider] ?? []
        return provider == "claudeAgent" ? aliases + ids.filter { !aliases.contains($0) } : ids
    }

    static func summary(_ p: ModelPick?) -> String {
        guard let p else { return "config.json" }
        return "\(name(p.provider)) \(p.model)" + (p.effort.map { ", \(effortName($0))" } ?? "")
    }

    static func effortName(_ e: Effort) -> String { e == .xhigh ? "extra high" : e.rawValue }
}

extension ModelRole {
    fileprivate var settingsTitle: String {
        switch self {
        case .interviewer: "Interviewer"
        case .researcher: "Researcher"
        case .planner: "Planner"
        case .refuter: "Refuter"
        case .question: "Questions"
        case .brief: "Decision briefs"
        case .digest: "Vault digests"
        case .newTask: "New task"
        case .builder: "Builder"
        case .verifier: "Verifier"
        case .decider: "Decider"
        }
    }
}

/// Provider, model (typed, with suggestions) and effort for one pick.
private struct PickControls: View {
    let label: String
    let pick: ModelPick
    let change: (ModelPick) -> Void
    @Environment(AppModel.self) private var model

    var body: some View {
        HStack(spacing: 6) {
            Picker("\(label) provider", selection: Binding(get: { pick.provider }, set: setProvider)) {
                ForEach(Providers.all, id: \.self) { Text(Providers.name($0)).tag($0) }
            }
            .labelsHidden().frame(width: 118)
            CommitField(title: "\(label) model", value: pick.model, prompt: "model") { m in var n = pick; n.model = m; change(n) }
                .labelsHidden().frame(width: 140)
            suggestions
            Picker("\(label) effort", selection: Binding(get: { pick.effort }, set: { e in var n = pick; n.effort = e; change(n) })) {
                Text("No effort").tag(Effort?.none)
                ForEach(Effort.allCases, id: \.self) { e in Text(Providers.effortName(e).capitalized).tag(Effort?.some(e)) }
            }
            .labelsHidden().frame(width: 108)
        }
    }

    private var suggestions: some View {
        Menu {
            ForEach(Providers.suggestions(pick.provider, known: model.modelIDs), id: \.self) { s in
                Button(s) { var n = pick; n.model = s; change(n) }
            }
            Divider()
            Button("Refresh list") { Task { await model.readModelIDs() } }
        } label: {
            Image(systemName: "chevron.down")
        }
        .menuStyle(.button)
        .buttonStyle(.borderless)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel("\(label) model suggestions")
    }

    private func setProvider(_ p: String) {
        guard p != pick.provider else { return }
        change(ModelPick(provider: p, model: Providers.start(p, known: model.modelIDs), effort: pick.effort))
    }
}

/// One role: its pick, or the line saying where it comes from with a Set button; optionally a button that goes back.
private struct PickRow: View {
    let label: String
    let pick: ModelPick?
    let unset: String
    let setTitle: String
    let template: ModelPick
    let clear: String?
    let change: (ModelPick?) -> Void

    var body: some View {
        LabeledContent(label) {
            if let pick {
                HStack(spacing: 6) {
                    PickControls(label: label, pick: pick) { change($0) }
                    if let clear { Button(clear) { change(nil) }.accessibilityLabel("\(label): \(clear)") }
                }
            } else {
                HStack {
                    Text(unset).foregroundStyle(.secondary)
                    Button(setTitle) { change(template) }.accessibilityLabel("\(setTitle) \(label)")
                }
            }
        }
    }
}

/// The ordered fallback for a role, at most 3.
private struct FallbackList: View {
    let role: ModelRole
    @Environment(AppModel.self) private var model

    var body: some View {
        let list = model.appSettings.models.fallback[role.rawValue] ?? []
        DisclosureGroup(list.isEmpty ? "No fallback" : list.count == 1 ? "1 fallback" : "\(list.count) fallbacks") {
            ForEach(Array(list.enumerated()), id: \.offset) { i, p in
                row(i, p, list)
            }
            Button("Add fallback") { save(list + [ModelPick(provider: "codex", model: Providers.start("codex", known: model.modelIDs))]) }
                .disabled(list.count >= 3)
                .accessibilityLabel("Add a fallback for \(role.settingsTitle)")
        }
    }

    private func row(_ i: Int, _ p: ModelPick, _ list: [ModelPick]) -> some View {
        HStack(spacing: 4) {
            Text("\(i + 1).").monospacedDigit().foregroundStyle(.secondary)
            PickControls(label: "\(role.settingsTitle) fallback \(i + 1)", pick: p) { n in var l = list; l[i] = n; save(l) }
            Button { var l = list; l.swapAt(i, i - 1); save(l) } label: { Image(systemName: "arrow.up") }
                .buttonStyle(.borderless).disabled(i == 0).accessibilityLabel("Move fallback \(i + 1) up")
            Button { var l = list; l.swapAt(i, i + 1); save(l) } label: { Image(systemName: "arrow.down") }
                .buttonStyle(.borderless).disabled(i == list.count - 1).accessibilityLabel("Move fallback \(i + 1) down")
            Button { var l = list; l.remove(at: i); save(l) } label: { Image(systemName: "minus.circle") }
                .buttonStyle(.borderless).accessibilityLabel("Remove fallback \(i + 1)")
        }
    }

    private func save(_ l: [ModelPick]) {
        var n = model.appSettings
        n.models.fallback[role.rawValue] = l.isEmpty ? nil : l
        model.setAppSettings(n)
    }
}

private struct GlobalRole: View {
    let role: ModelRole
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            PickRow(label: role.settingsTitle, pick: model.appSettings.models[role],
                    unset: role.isDispatcher ? "From config.json" : "Built-in", setTitle: "Set",
                    template: ModelPick(provider: "claudeAgent", model: "sonnet"),
                    clear: role.isDispatcher ? "Use config.json" : nil) { p in
                var n = model.appSettings
                n.models[role] = p
                model.setAppSettings(n)
            }
            FallbackList(role: role)
        }
    }
}

private struct ModelsTab: View {
    @Environment(AppModel.self) private var model
    @State private var refreshing = false

    var body: some View {
        Form {
            SettingsProblems()
            Section {
                ForEach(ModelRole.allCases.filter { !$0.isDispatcher }, id: \.self) { GlobalRole(role: $0) }
            } header: {
                HStack {
                    Text("In Cherry Flow")
                    Spacer()
                    Button(refreshing ? "Reading models" : "Refresh list") {
                        refreshing = true
                        Task { await model.readModelIDs(); refreshing = false }
                    }
                    .disabled(refreshing)
                    .accessibilityLabel("Refresh the list of models from t3ctl")
                }
            }
            Section("Dispatcher") {
                ForEach(ModelRole.allCases.filter(\.isDispatcher), id: \.self) { GlobalRole(role: $0) }
            }
            QuotaSection()
            Section { Caption(text: "Applies to new cards. Aliases (opus, sonnet, haiku, fable) become model ids when a card starts.") }
        }
        .formStyle(.grouped)
        .frame(width: 780, height: 680)
    }
}

private struct QuotaSection: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        let q = model.appSettings.quota
        Section("When quota runs low") {
            Stepper(value: percent(model.setting(\.quota.down)), in: 5...90, step: 5) {
                LabeledContent("Switch away below") { Text("\(Int((q.down * 100).rounded())) %").monospacedDigit() }
            }
            Stepper(value: percent(model.setting(\.quota.up)), in: 5...95, step: 5) {
                LabeledContent("Come back above") { Text("\(Int((q.up * 100).rounded())) %").monospacedDigit() }
            }
            Stepper(value: model.setting(\.quota.coolDownMinutes), in: 1...240) {
                LabeledContent("Wait at least") { Text("\(q.coolDownMinutes) min").monospacedDigit() }
            }
            Caption(text: "Switches to the role's fallback, never to a provider the card already tried.")
        }
    }
}

// MARK: - Projects

private struct ProjectsTab: View {
    @Environment(AppModel.self) private var model
    @AppStorage(SettingsKeys.project) private var picked = ""

    var body: some View {
        let projects = model.knownProjects
        let shown: String? = projects.contains(picked) ? Optional(picked) : projects.first
        HStack(spacing: 0) {
            List(projects, id: \.self, selection: Binding<String?>(get: { shown }, set: { picked = $0 ?? "" })) { p in
                Text(p)
            }
            .frame(width: 180)
            .accessibilityLabel("Projects")
            Divider()
            if let shown {
                ProjectForm(project: shown).id(shown)
            } else {
                Text("No project yet: projects appear with their first card.").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(width: 860, height: 680)
    }
}

private struct ProjectForm: View {
    let project: String

    var body: some View {
        Form {
            SettingsProblems()
            VaultSection(project: project)
            GraphifySection(project: project)
            StageDefaults(project: project)
            ProjectDispatcherSection(project: project)
            ProjectModelsSection(project: project)
            UrgencySection(project: project)
        }
        .formStyle(.grouped)
    }
}

private func vaultLine(_ v: VaultProjectStatus) -> String {
    if v.conflict { return "Conflict with GitHub: resolve it in the folder" }
    if let p = v.problem { return p }
    let repo = v.repo.map { "private ✓ \($0)" } ?? "local only"
    return v.pending > 0 ? "\(repo) · \(v.pending) waiting" : repo
}

private struct VaultSection: View {
    let project: String
    @Environment(AppModel.self) private var model
    @State private var moving: PickedFolder?

    var body: some View {
        let folder = model.vaultFolder(project)
        let status = model.vaultStatus(of: project)
        Section("Vault") {
            LabeledContent("Folder") { Text(folder.path).textSelection(.enabled).lineLimit(2).truncationMode(.middle) }
            if let status {
                Text(vaultLine(status)).font(.callout).foregroundStyle(status.conflict || status.problem != nil ? Color.amber : .secondary)
            } else {
                Caption(text: "No vault yet: one is made at the project's first event.")
            }
            if let line = model.vaultMoves[project] { Text(line).font(.callout).foregroundStyle(.secondary) }
            HStack {
                Button("Open in Obsidian") { model.open(URL(string: "obsidian://open?path=" + (folder.path.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""))!) }
                if status != nil && status?.repo == nil { Button("Create private repo…") { model.offerRepoAgain(project) } }
                Button("Change…") { moving = chooseFolder("Choose the folder for the \(project) vault", from: folder.deletingLastPathComponent()).map { PickedFolder(url: $0) } }
            }
            Toggle("Pause pushes to GitHub", isOn: pausedBinding)
            Caption(text: "Paused, the vault still commits on this Mac; it pushes again when you turn this off.")
        }
        .sheet(item: $moving) { picked in
            VaultMoveSheet(project: project, url: picked.url) { moving = nil }
        }
    }

    private var pausedBinding: Binding<Bool> {
        Binding(get: { model.appSettings.vaultSync.paused.contains(project) }, set: { on in
            var n = model.appSettings
            if on { n.vaultSync.paused.insert(project) } else { n.vaultSync.paused.remove(project) }
            model.setAppSettings(n)
        })
    }
}

/// The folder picked for a vault, for the sheet that asks Move or Adopt.
private struct PickedFolder: Identifiable {
    let url: URL
    var id: String { url.path }
}

private func vaultProblemLine(_ p: VaultFolderProblem) -> String {
    switch p {
    case .cloudSynced(let service): "\(service) syncs this folder, and a synced vault breaks git. Pick a folder it does not sync."
    case .insideLibrary: "It is inside Library. Pick a folder you can see in Finder."
    case .nested(let outer): "It is inside another repo or vault: \(outer)."
    case .containsRepoOrVault(let inner): "It holds a repo or vault: \(inner)."
    case .otherRemote(let remote): "It is a repo that pushes to \(remote), not to this project's vault repo."
    case .notEmpty: "It is neither empty nor this project's vault. Pick an empty folder, or Move instead."
    case .notWritable: "Cherry Flow cannot write to it."
    case .sameFolder: "The vault is already in this folder."
    }
}

/// Move the vault to the folder, or adopt the folder as the vault. Says what refuses it, then does it with progress.
private struct VaultMoveSheet: View {
    let project: String
    let url: URL
    let done: () -> Void
    @Environment(AppModel.self) private var model
    @State private var mode: VaultRelocation = .move
    @State private var running = false
    @State private var result: String?
    @State private var succeeded = false
    @State private var recheck = 0

    var body: some View {
        let problems = model.checkVaultFolder(project: project, url: url, mode: mode)
        let blockers = model.vaultMoveBlockers(project: project)
        let started = running || result != nil
        VStack(spacing: 0) {
            Form {
                choice
                if !running && !succeeded && (!problems.isEmpty || !blockers.isEmpty) { stops(problems, blockers) }
                if started { progress }
            }
            .formStyle(.grouped)
            .id(recheck)
            HStack {
                Spacer()
                Button(succeeded ? "Done" : "Cancel", action: done)
                    .keyboardShortcut(.cancelAction)
                    .disabled(running)
                Button("Go", action: go)
                    .keyboardShortcut(.defaultAction)
                    .disabled(running || succeeded || problems.contains(where: \.refuses) || !blockers.isEmpty)
            }
            .padding(16)
        }
        .frame(width: 520, height: 420)
    }

    private var choice: some View {
        Section {
            LabeledContent("New folder") { Text(url.path).textSelection(.enabled).lineLimit(2).truncationMode(.middle) }
            Picker("What to do", selection: $mode) {
                Text("Move the vault there").tag(VaultRelocation.move)
                Text("Adopt that folder").tag(VaultRelocation.adopt)
            }
            .pickerStyle(.radioGroup)
            .disabled(running || succeeded)
            Caption(text: mode == .move
                    ? "Pauses pushes, copies the vault, checks the copy, then removes the old folder."
                    : "Uses the folder as it is: empty, or this project's vault. The old folder is left alone.")
        }
    }

    private func stops(_ problems: [VaultFolderProblem], _ blockers: [String]) -> some View {
        Section("Before it can start") {
            ForEach(problems.map(vaultProblemLine), id: \.self) { Text($0).foregroundStyle(Color.amber).fixedSize(horizontal: false, vertical: true) }
            ForEach(blockers, id: \.self) { Text($0).foregroundStyle(Color.amber) }
            Button("Check again") { recheck += 1 }
        }
    }

    private var progress: some View {
        Section {
            if running { HStack { Working(); Text(model.vaultMoves[project] ?? "Starting") } }
            if let result { Text(result).foregroundStyle(succeeded ? Color.primary : Color.amber).fixedSize(horizontal: false, vertical: true) }
        }
    }

    private func go() {
        running = true; result = nil
        Task {
            let problem = await model.relocateVault(project: project, to: url, mode: mode)
            succeeded = problem == nil
            result = problem ?? (mode == .move ? "Moved. In Obsidian, use Open folder as vault on the new folder." : "Adopted. In Obsidian, use Open folder as vault on the new folder.")
            running = false
        }
    }
}

private struct GraphifySection: View {
    let project: String
    @Environment(AppModel.self) private var model
    var body: some View {
        let check = model.toolCheck["graphify"]
        Section("Graphify") {
            Toggle("Map the code with graphify for this project's cards", isOn: Binding(
                get: { model.step9(project).graphify ?? true },
                set: { on in var n = model.step9(project); n.graphify = on ? nil : false; model.setStep9(project, n) }))
            if let check, !model.toolLooksFine(check) {
                Text("Needs graphify installed: \(check). Cards build without it meanwhile.").font(.callout).foregroundStyle(Color.amber)
            } else {
                Caption(text: check.map { "Needs graphify installed: \($0)." } ?? "Needs graphify installed. Check it in Advanced.")
            }
        }
    }
}

/// Step 8: a project's default stages and its environments.
private struct StageDefaults: View {
    let project: String
    @Environment(AppModel.self) private var model

    var body: some View {
        let s = model.projectSettings(project)
        Section("Stages") {
            HStack(spacing: 14) {
                ForEach(StageKind.allCases, id: \.self) { k in
                    Toggle(k.rawValue, isOn: Binding(get: { s.stages.contains(k) }, set: { on in
                        var n = model.projectSettings(project)
                        if on { n.stages.insert(k) } else { n.stages.remove(k) }
                        model.setProjectSettings(project, n)
                    }))
                }
            }
            field("Dev name", s.devName, prompt: "staging") { n, v in n.devName = v }
            field("Dev URL", s.devURL) { n, v in n.devURL = v }
            field("Prod URL", s.prodURL) { n, v in n.prodURL = v }
            field("Vault owner", s.vaultOwner, prompt: "GitHub owner") { n, v in n.vaultOwner = v }
            Caption(text: "New features start with these stages; you can change them in the interview. Each stage waits for your approval.")
        }
    }

    private func field(_ title: String, _ value: String?, prompt: String? = nil, _ write: @escaping (inout ProjectSettings, String?) -> Void) -> some View {
        CommitField(title: title, value: value ?? "", prompt: prompt) { text in
            var n = model.projectSettings(project)
            write(&n, text.isEmpty ? nil : text)
            model.setProjectSettings(project, n)
        }
    }
}

private struct ProjectDispatcherSection: View {
    let project: String
    @Environment(AppModel.self) private var model
    var body: some View {
        Section("Dispatcher") {
            OptionalCount(title: "Cards at once (WIP)", value: model.step9(project).wip, range: 1...20, start: 2) { model.projectSetting(project, \.wip).wrappedValue = $0 }
            Caption(text: "Applies to new cards.")
        }
    }
}

private struct ProjectModelsSection: View {
    let project: String
    @Environment(AppModel.self) private var model

    var body: some View {
        let overrides = model.step9(project).models ?? [:]
        Section("Models for this project") {
            ForEach(ModelRole.allCases, id: \.self) { role in
                PickRow(label: role.settingsTitle, pick: overrides[role.rawValue],
                        unset: "Default: \(Providers.summary(model.appSettings.models[role]))", setTitle: "Override",
                        template: model.appSettings.models[role] ?? ModelPick(provider: "claudeAgent", model: "sonnet"),
                        clear: "Use default") { p in save(role, p) }
            }
            Caption(text: "Applies to new cards. A verifier is never put on its author's provider.")
        }
    }

    private func save(_ role: ModelRole, _ p: ModelPick?) {
        var n = model.step9(project)
        var m = n.models ?? [:]
        m[role.rawValue] = p
        n.models = m.isEmpty ? nil : m
        model.setStep9(project, n)
    }
}

private struct UrgencySection: View {
    let project: String
    @Environment(AppModel.self) private var model
    var body: some View {
        Section("Nudges") {
            Picker("Urgency", selection: Binding(get: { model.step9(project).nudgeFactor ?? 1 }, set: { f in
                var n = model.step9(project); n.nudgeFactor = f == 1 ? nil : f; model.setStep9(project, n)
            })) {
                Text("Twice as urgent").tag(0.5)
                Text("Normal").tag(1.0)
                Text("Half as urgent").tag(2.0)
            }
        }
    }
}

// MARK: - Dispatcher

private struct DispatcherTab: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        Form {
            if !model.overridesApplied {
                Section {
                    Label("Saved, not in effect yet: run bash specs/step-9/apply.sh apply once.", systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(Color.amber).textSelection(.enabled)
                }
            }
            SettingsProblems()
            if model.settingsRepos.isEmpty {
                Section { Caption(text: "No repos yet: they come from the dispatcher's config.json.") }
            }
            ForEach(model.settingsRepos, id: \.self) { RepoSection(repo: $0) }
            Section { Caption(text: "Applies to new cards.") }
        }
        .formStyle(.grouped)
        .frame(width: 680, height: 640)
    }
}

private struct RepoSection: View {
    let repo: String
    @Environment(AppModel.self) private var model

    var body: some View {
        let r = model.appSettings.repos[repo] ?? RepoSettings()
        Section(repo) {
            TriState(title: "Require checks", value: model.repoSetting(repo, \.requireCi))
            TriState(title: "Converge", value: model.repoSetting(repo, \.converge))
            OptionalCount(title: "Max re-verifies", value: r.maxReverifies, range: 0...10, start: 2) { model.repoSetting(repo, \.maxReverifies).wrappedValue = $0 }
            OptionalCount(title: "Max rulings", value: r.maxRulings, range: 0...10, start: 2) { model.repoSetting(repo, \.maxRulings).wrappedValue = $0 }
            ForEach(ModelRole.allCases.filter(\.isDispatcher), id: \.self) { role in
                PickRow(label: role.settingsTitle, pick: r.models[role.rawValue],
                        unset: "Default: \(Providers.summary(model.appSettings.models[role]))", setTitle: "Override",
                        template: model.appSettings.models[role] ?? ModelPick(provider: "claudeAgent", model: "opus"),
                        clear: "Use default") { p in
                    var m = (model.appSettings.repos[repo] ?? RepoSettings()).models
                    m[role.rawValue] = p
                    model.repoSetting(repo, \.models).wrappedValue = m
                }
            }
        }
    }
}

// MARK: - Advanced

private struct AdvancedTab: View {
    var body: some View {
        Form {
            SettingsProblems()
            T3Section()
            VaultSyncSection()
            PathsSection()
            UpkeepSection()
        }
        .formStyle(.grouped)
        .frame(width: 600, height: 680)
    }
}

private struct T3Section: View {
    @Environment(AppModel.self) private var model
    @State private var connecting = false
    var body: some View {
        Section("T3 Code") {
            Text(model.t3.problem ?? "Connected, read-only").foregroundStyle(model.t3.problem == nil ? Color.primary : Color.amber)
            Button(connecting ? "Connecting" : "Connect T3") { connecting = true; Task { await model.connectT3(); connecting = false } }.disabled(connecting)
            Caption(text: "Creates a read-only access token in T3, valid for 90 days, and keeps it in your Keychain.")
        }
    }
}

private struct VaultSyncSection: View {
    @Environment(AppModel.self) private var model
    @AppStorage(SettingsKeys.tab) private var tab: SettingsTab = .advanced
    @AppStorage(SettingsKeys.project) private var picked = ""

    var body: some View {
        let s = model.appSettings.vaultSync
        Section("Vault sync") {
            Stepper(value: model.setting(\.vaultSync.pushMinutes), in: 1...60) {
                LabeledContent("Push every") { Text("\(s.pushMinutes) min").monospacedDigit() }
            }
            Toggle("Write Haiku digests of each day", isOn: model.setting(\.vaultSync.digests))
            ForEach(model.vaultStatus, id: \.project) { v in
                LabeledContent(v.project) {
                    HStack {
                        Text(s.paused.contains(v.project) ? "Paused" : vaultLine(v)).font(.callout)
                            .foregroundStyle(v.conflict || v.problem != nil ? Color.amber : .secondary).lineLimit(1)
                        Button("Settings…") { picked = v.project; tab = .projects }.accessibilityLabel("Open the \(v.project) project settings")
                    }
                }
            }
        }
    }
}

private struct PathsSection: View {
    @Environment(AppModel.self) private var model
    @State private var checking = false

    var body: some View {
        let u = model.appSettings.upkeep
        Section("Paths") {
            path("t3ctl", u.t3ctlPath, unset: "From config.json", \.upkeep.t3ctlPath)
            path("graphify", u.graphifyPath, unset: "Found on PATH", \.upkeep.graphifyPath)
            HStack {
                Button(checking ? "Checking" : "Check") { checking = true; Task { await model.checkTools(); checking = false } }.disabled(checking)
                if checking { Working() }
            }
            ForEach(model.toolCheck.keys.sorted(), id: \.self) { name in
                let value = model.toolCheck[name] ?? ""
                LabeledContent(name) { Text(value).foregroundStyle(model.toolLooksFine(value) ? Color.secondary : Color.amber).textSelection(.enabled) }
            }
        }
    }

    private func path(_ name: String, _ value: String?, unset: String, _ key: WritableKeyPath<AppSettings, String?>) -> some View {
        HStack {
            CommitField(title: name, value: value ?? "", prompt: unset) { t in model.setting(key).wrappedValue = t.isEmpty ? nil : t }
            Button("Choose…") { if let url = chooseTool("Choose \(name)") { model.setting(key).wrappedValue = url.path } }
                .accessibilityLabel("Choose the \(name) program")
        }
    }
}

private struct UpkeepSection: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        let u = model.appSettings.upkeep
        Section("Upkeep") {
            Stepper(value: model.setting(\.upkeep.backupsKept), in: 1...60) {
                LabeledContent("Backups kept") { Text("\(u.backupsKept)").monospacedDigit() }
            }
            Stepper(value: model.setting(\.upkeep.featureFilesDays), in: 1...365) {
                LabeledContent("Remove feature drafts' files after") { Text("\(u.featureFilesDays) days").monospacedDigit() }
            }
            Picker("Interviewer questions", selection: model.setting(\.upkeep.interviewBudget)) {
                Text("Automatic").tag(Int?.none)
                ForEach(3...15, id: \.self) { n in Text("\(n)").tag(Int?.some(n)) }
            }
            Caption(text: "Automatic asks 4, 7 or 10 questions by the feature's size.")
        }
    }
}
