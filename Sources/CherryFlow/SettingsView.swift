import AppKit
import CherryCore
import ServiceManagement
import SwiftUI
import UniformTypeIdentifiers

// Step 9: the Settings window. Toolbar tabs as the HIG asks (General, Models, Projects, Dispatcher, iPad, Advanced), each its own size,
// reopening on the last tab. Plain grouped forms, no custom glass. Every change goes through `setAppSettings` or `setStep9`,
// which refuse what is wrong and say why in `settingsProblems`.

enum SettingsTab: String {
    case general, models, projects, dispatcher, ipad, advanced
}

/// The keys the window keeps in UserDefaults: the last tab and the project picked in Projects.
enum SettingsKeys {
    static let tab = "settingsTab"
    static let project = "settingsProject"
}

struct SettingsView: View {
    @AppStorage(SettingsKeys.tab) private var tab: SettingsTab = .general

    var body: some View {
        TabView(selection: $tab) {
            Tab("General", systemImage: "gearshape", value: SettingsTab.general) { GeneralTab() }
            Tab("Models", systemImage: "cpu", value: SettingsTab.models) { ModelsTab() }
            Tab("Projects", systemImage: "folder", value: SettingsTab.projects) { ProjectsTab() }
            Tab("Dispatcher", systemImage: "arrow.triangle.branch", value: SettingsTab.dispatcher) { DispatcherTab() }
            Tab("iPad", systemImage: "ipad", value: SettingsTab.ipad) { IPadTab() }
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

    /// Saves one setting; true when it was accepted.
    fileprivate func saveSetting<T>(_ path: WritableKeyPath<AppSettings, T>, _ value: T) -> Bool {
        var n = appSettings
        n[keyPath: path] = value
        return setAppSettings(n).isEmpty
    }

    /// A repo's setting. A repo left with nothing set is dropped from the file.
    fileprivate func repoSetting<T>(_ repo: String, _ path: WritableKeyPath<RepoSettings, T>) -> Binding<T> {
        Binding(get: { (self.appSettings.repos[repo] ?? RepoSettings())[keyPath: path] }, set: { value in
            _ = self.saveRepo(repo, path, value)
        })
    }

    fileprivate func saveRepo<T>(_ repo: String, _ path: WritableKeyPath<RepoSettings, T>, _ value: T) -> Bool {
        var n = appSettings
        var r = n.repos[repo] ?? RepoSettings()
        r[keyPath: path] = value
        n.repos[repo] = r == RepoSettings() ? nil : r
        return setAppSettings(n).isEmpty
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
        let m = (c.hour ?? 0) * 60 + (c.minute ?? 0)
        if m != minutes.wrappedValue { minutes.wrappedValue = m }
    })
}

/// A share of quota (0…1) as whole percent.
private func percent(_ share: Binding<Double>) -> Binding<Int> {
    Binding(get: { Int((share.wrappedValue * 100).rounded()) }, set: { share.wrappedValue = Double($0) / 100 })
}

private func hoursText(_ h: Double) -> String { h == h.rounded() ? "\(Int(h)) h" : String(format: "%.1f h", h) }

// MARK: - Shared pieces

/// Every tab's form: grouped, its own size, and what the last change could not do is forgotten when the tab goes.
private struct SettingsForm: ViewModifier {
    let width: CGFloat
    let height: CGFloat
    @Environment(AppModel.self) private var model
    func body(content: Content) -> some View {
        content
            .formStyle(.grouped)
            .frame(width: width, height: height)
            .onDisappear { model.settingsProblems = [] }
    }
}

extension View {
    fileprivate func settingsForm(width: CGFloat, height: CGFloat) -> some View { modifier(SettingsForm(width: width, height: height)) }
}

/// What the last change could not do, in amber, at the top of a form.
private struct SettingsProblems: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        if let kept = model.settingsFileProblem {
            Section {
                Label(kept, systemImage: "exclamationmark.triangle.fill").foregroundStyle(Color.amber).fixedSize(horizontal: false, vertical: true)
            }
        }
        if !model.settingsProblems.isEmpty {
            Section("Not saved") {
                ForEach(model.settingsProblems, id: \.self) { p in
                    Label(p, systemImage: "exclamationmark.triangle.fill").foregroundStyle(Color.amber).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}

/// Shown while the dispatcher does not read the overrides file yet. The tab reads `overridesApplied` once, when it appears.
private struct OverridesBanner: View {
    var body: some View {
        Section {
            Label("Saved, not in effect yet: run bash specs/step-9/apply.sh apply once.", systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(Color.amber).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct Caption: View {
    let text: String
    var body: some View { Text(text).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
}

/// A text field that saves when he presses Return or leaves it, not on every key (each save rewrites the overrides file).
/// `commit` returns false when the change was refused: the field then shows the saved value again.
private struct CommitField: View {
    let title: String
    let value: String
    var prompt: String? = nil
    let commit: (String) -> Bool
    @State private var text = ""
    @State private var committed: String?
    @FocusState private var focused: Bool

    var body: some View {
        TextField(title, text: $text, prompt: prompt.map { Text($0) })
            .focused($focused)
            .onSubmit(save)
            .onAppear { text = value }
            .onChange(of: focused) { _, now in if !now { save() } }
            .onChange(of: value) { _, now in
                if !focused || text == committed { text = now }
                if now != committed { committed = nil }
            }
            .onDisappear(perform: save)
    }

    private func save() {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t != value, t != committed else { return }
        if commit(t) { committed = t } else { committed = nil; text = value }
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

/// config.json (or another default) / On / Off.
private struct TriState: View {
    let title: String
    @Binding var value: Bool?
    var unset = "config.json"
    var body: some View {
        Picker(title, selection: $value) {
            Text(unset).tag(Bool?.none)
            Text("On").tag(Bool?.some(true))
            Text("Off").tag(Bool?.some(false))
        }
        .pickerStyle(.segmented)
    }
}

@MainActor private func chooseFolder(_ message: String, from: URL? = nil) -> URL? {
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

@MainActor private func chooseTool(_ message: String) -> URL? {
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
        .settingsForm(width: 540, height: 640)
    }
}

private struct DispatcherFolderSection: View {
    @Environment(AppModel.self) private var model
    @State private var choosing = false
    var body: some View {
        Section("Dispatcher folder") {
            Text(model.folder).textSelection(.enabled)
            Button("Choose folder") { choosing = true }
                .disabled(model.sample)
                .fileImporter(isPresented: $choosing, allowedContentTypes: [UTType.folder]) { result in
                    if case .success(let url) = result { model.folder = url.path; model.writeOverrides() }
                }
            Caption(text: "Cherry Flow only reads from it, and writes its own dispatcher-overrides.json in Application Support.")
        }
    }
}

private struct NotificationsSection: View {
    @Environment(AppModel.self) private var model
    @State private var atLogin = SMAppService.mainApp.status == .enabled
    @State private var loginNote: String?

    var body: some View {
        Section("Notifications") {
            Text(model.notificationProblem ?? "Allowed").foregroundStyle(model.notificationProblem == nil ? Color.primary : Color.amber)
                .task { await model.checkNotifications(); readLogin() }
            HStack {
                Button("Send a test") { model.testNotification() }
                Button("Open System Settings") { model.open(URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension")!) }
            }
            Caption(text: "New decisions, stuck agents, a dispatcher that stopped and a full disk. They only arrive while Cherry Flow runs.")
            Toggle("Open at login, in the menu bar only", isOn: Binding(get: { atLogin }, set: setLogin)).disabled(model.sample)
            if let loginNote { Text(loginNote).font(.callout).foregroundStyle(Color.amber) }
        }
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

/// Provider, model (typed, with suggestions) and effort for one pick. `change` returns false when the change was refused.
private struct PickControls: View {
    let label: String
    let pick: ModelPick
    let change: (ModelPick) -> Bool
    @Environment(AppModel.self) private var model

    var body: some View {
        HStack(spacing: 6) {
            Picker("\(label) provider", selection: Binding(get: { pick.provider }, set: setProvider)) {
                ForEach(Providers.all, id: \.self) { Text(Providers.name($0)).tag($0) }
            }
            .labelsHidden().frame(width: 118)
            CommitField(title: "\(label) model", value: pick.model, prompt: "model") { m in
                guard !m.isEmpty else { return false } // an empty model is never saved
                var n = pick; n.model = m
                return change(n)
            }
            .labelsHidden().frame(width: 140)
            suggestions
            Picker("\(label) effort", selection: Binding(get: { pick.effort }, set: { e in var n = pick; n.effort = e; _ = change(n) })) {
                Text("No effort").tag(Effort?.none)
                ForEach(efforts(for: pick.provider), id: \.self) { e in Text(Providers.effortName(e).capitalized).tag(Effort?.some(e)) }
            }
            .labelsHidden().frame(width: 108)
        }
    }

    private var suggestions: some View {
        Menu {
            ForEach(Providers.suggestions(pick.provider, known: model.modelIDs), id: \.self) { s in
                Button(s) { var n = pick; n.model = s; _ = change(n) }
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
        let start = Providers.start(p, known: model.modelIDs)
        let effort = pick.effort.flatMap { efforts(for: p).contains($0) ? $0 : nil } // one the new provider does not offer goes
        _ = change(ModelPick(provider: p, model: start.isEmpty ? pick.model : start, effort: effort))
    }
}

/// One role: its pick, or the line saying where it comes from with a Set button; optionally a button that goes back.
/// `stacked` puts the controls under the label, for the narrower forms of Projects and Dispatcher.
private struct PickRow: View {
    let label: String
    let pick: ModelPick?
    let unset: String
    let setTitle: String
    let template: ModelPick
    let clear: String?
    var stacked = false
    let change: (ModelPick?) -> Bool

    var body: some View {
        if stacked {
            VStack(alignment: .leading, spacing: 6) {
                Text(label)
                controls
            }
        } else {
            LabeledContent(label) { controls }
        }
    }

    @ViewBuilder private var controls: some View {
        if let pick {
            HStack(spacing: 6) {
                PickControls(label: label, pick: pick) { change($0) }
                if let clear { Button(clear) { _ = change(nil) }.accessibilityLabel("\(label): \(clear)") }
            }
        } else {
            HStack {
                Text(unset).foregroundStyle(.secondary)
                Button(setTitle) { _ = change(template) }.accessibilityLabel("\(setTitle) \(label)")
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
            Button("Add fallback") { _ = save(list + [ModelPick(provider: "codex", model: Providers.start("codex", known: model.modelIDs))]) }
                .disabled(list.count >= 3)
                .accessibilityLabel("Add a fallback for \(role.settingsTitle)")
        }
    }

    private func row(_ i: Int, _ p: ModelPick, _ list: [ModelPick]) -> some View {
        HStack(spacing: 4) {
            Text("\(i + 1).").monospacedDigit().foregroundStyle(.secondary)
            PickControls(label: "\(role.settingsTitle) fallback \(i + 1)", pick: p) { n in var l = list; l[i] = n; return save(l) }
            Button { var l = list; l.swapAt(i, i - 1); _ = save(l) } label: { Image(systemName: "arrow.up") }
                .buttonStyle(.borderless).disabled(i == 0).accessibilityLabel("Move fallback \(i + 1) up")
            Button { var l = list; l.swapAt(i, i + 1); _ = save(l) } label: { Image(systemName: "arrow.down") }
                .buttonStyle(.borderless).disabled(i == list.count - 1).accessibilityLabel("Move fallback \(i + 1) down")
            Button { var l = list; l.remove(at: i); _ = save(l) } label: { Image(systemName: "minus.circle") }
                .buttonStyle(.borderless).accessibilityLabel("Remove fallback \(i + 1)")
        }
    }

    private func save(_ l: [ModelPick]) -> Bool {
        var n = model.appSettings
        n.models.fallback[role.rawValue] = l.isEmpty ? nil : l
        return model.setAppSettings(n).isEmpty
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
                return model.setAppSettings(n).isEmpty
            }
            FallbackList(role: role)
        }
    }
}

private struct ModelsTab: View {
    @Environment(AppModel.self) private var model
    @State private var refreshing = false
    @State private var applied = true

    var body: some View {
        Form {
            if !applied { OverridesBanner() }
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
        .settingsForm(width: 780, height: 680)
        .task {
            applied = model.overridesApplied
            if model.modelIDs == nil { await model.readModelIDs() }
        }
    }
}

private struct QuotaSection: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        let q = model.appSettings.quota
        let down = Int((q.down * 100).rounded()), up = Int((q.up * 100).rounded())
        Section("When quota runs low") {
            // Switching back needs at least 5 points more than switching away, so it never ping-pongs.
            Stepper(value: percent(model.setting(\.quota.down)), in: 5...max(5, up - 5), step: 5) {
                LabeledContent("Switch away below") { Text("\(down) %").monospacedDigit() }
            }
            Stepper(value: percent(model.setting(\.quota.up)), in: min(95, down + 5)...95, step: 5) {
                LabeledContent("Come back above") { Text("\(up) %").monospacedDigit() }
            }
            Stepper(value: model.setting(\.quota.coolDownMinutes), in: 1...240) {
                LabeledContent("Wait at least") { Text("\(q.coolDownMinutes) min").monospacedDigit() }
            }
            Caption(text: "Cherry Flow's own helpers move to the fallback when a provider runs out, and back after the wait. The percentages are used only when quota data is available; the dispatcher keeps its own switch when a provider runs out.")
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
            VStack(spacing: 0) {
                List(projects, id: \.self, selection: Binding<String?>(get: { shown }, set: { picked = $0 ?? "" })) { p in
                    Text(p)
                }
                .accessibilityLabel("Projects")
                // Step 10: Add project… opens in the main window.
                HStack {
                    Button { openAddProject(model) } label: { Image(systemName: "plus").frame(width: 22, height: 22) }
                        .buttonStyle(.borderless)
                        .help("Add project… (⇧⌘N)")
                        .accessibilityLabel("Add project")
                    Spacer()
                }
                .padding(6)
            }
            .frame(width: 180)
            Divider()
            if let shown {
                ProjectForm(project: shown).id(shown)
            } else {
                Text("No project yet: projects appear with their first card.").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(width: 900, height: 680)
    }
}

private struct ProjectForm: View {
    let project: String
    @Environment(AppModel.self) private var model
    @State private var applied = true
    @State private var business = true
    @State private var graphifyConfigured = true

    var body: some View {
        Form {
            if !applied { OverridesBanner() }
            SettingsProblems()
            VaultSection(project: project)
            GraphifySection(project: project, configured: graphifyConfigured)
            StageDefaults(project: project)
            ProjectDispatcherSection(project: project, business: business)
            ProjectModelsSection(project: project, business: business)
            UrgencySection(project: project)
            if model.step9(project).added?.building == true { StopBuildingSection(project: project) }
        }
        .formStyle(.grouped)
        .onDisappear { model.settingsProblems = [] }
        .task {
            applied = model.overridesApplied
            business = model.projectBusiness()(project) != nil
            graphifyConfigured = model.graphifyConfigured
            if model.modelIDs == nil { await model.readModelIDs() }
            if model.toolCheck.isEmpty && !model.sample { await model.checkTools() }
        }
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
        let status = model.projectVaultStatus(project)
        Section("Vault") {
            LabeledContent("Folder") { Text(folder.path).textSelection(.enabled).lineLimit(2).truncationMode(.middle) }
            if let status {
                Text(vaultLine(status)).font(.callout).foregroundStyle(status.conflict || status.problem != nil ? Color.amber : .secondary)
            } else {
                Caption(text: "No vault yet: one is made at the project's first event.")
            }
            if let line = model.vaultMoves[project] { Text(line).font(.callout).foregroundStyle(.secondary) }
            HStack {
                if status != nil {
                    Button("Open in Obsidian") { model.open(URL(string: "obsidian://open?path=" + (folder.path.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""))!) }
                }
                if let status, status.repo == nil {
                    Button("Create private repo…") { model.offerRepoAgain(project) }.disabled(model.sample)
                }
                Button("Change…") { moving = chooseFolder("Choose the folder for the \(project) vault", from: folder.deletingLastPathComponent()).map { PickedFolder(url: $0) } }
                    .disabled(model.sample)
            }
            .sheet(item: $moving) { picked in
                VaultMoveSheet(project: project, url: picked.url) { moving = nil }
            }
            Toggle("Pause pushes to GitHub", isOn: pausedBinding)
            Caption(text: "Paused, the vault still commits on this Mac; it pushes again when you turn this off.")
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

/// Move the vault to the folder, or adopt the folder as the vault. Says what refuses it, then does it with progress.
/// The folder checks walk folders and run git, so they run on appear, on a change of mode, on Check again and after a
/// failed Go, never while drawing.
private struct VaultMoveSheet: View {
    let project: String
    let url: URL
    let done: () -> Void
    @Environment(AppModel.self) private var model
    @State private var mode: VaultRelocation = .move
    @State private var problems: [VaultFolderProblem] = []
    @State private var blockers: [String] = []
    @State private var checked = false
    @State private var running = false
    @State private var result: String?
    @State private var succeeded = false

    var body: some View {
        VStack(spacing: 0) {
            Form {
                choice
                if !running && !succeeded && (!problems.isEmpty || !blockers.isEmpty) { stops }
                if running || result != nil { progress }
            }
            .formStyle(.grouped)
            HStack {
                Spacer()
                Button(succeeded ? "Done" : "Cancel", action: done)
                    .keyboardShortcut(.cancelAction)
                    .disabled(running)
                Button("Go", action: go)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!checked || running || succeeded || problems.contains(where: \.refuses) || !blockers.isEmpty)
            }
            .padding(16)
        }
        .frame(width: 520, height: 420)
        .onAppear(perform: recheck)
        .onChange(of: mode) { _, _ in recheck() }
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

    private var stops: some View {
        Section("Before it can start") {
            ForEach(problems.map(\.explanation), id: \.self) { Text($0).foregroundStyle(Color.amber).fixedSize(horizontal: false, vertical: true) }
            ForEach(blockers, id: \.self) { Text($0).foregroundStyle(Color.amber) }
            Button("Check again", action: recheck)
        }
    }

    private var progress: some View {
        Section {
            if running { HStack { Working(); Text(model.vaultMoves[project] ?? "Starting") } }
            if let result { Text(result).foregroundStyle(succeeded ? Color.primary : Color.amber).fixedSize(horizontal: false, vertical: true) }
        }
    }

    private func recheck() {
        checked = false
        let asked = (mode, url)
        Task {
            let found = await model.checkVaultFolder(project: project, url: asked.1, mode: asked.0)
            guard asked.0 == mode, asked.1 == url else { return } // a newer check is on its way
            problems = found
            blockers = model.vaultMoveBlockers(project: project)
            checked = true
        }
    }

    private func go() {
        running = true; result = nil
        Task {
            let problem = await model.relocateVault(project: project, to: url, mode: mode)
            succeeded = problem == nil
            result = problem ?? (mode == .move ? "Moved. In Obsidian, use Open folder as vault on the new folder." : "Adopted. In Obsidian, use Open folder as vault on the new folder.")
            running = false
            if !succeeded { recheck() }
        }
    }
}

private struct GraphifySection: View {
    let project: String
    let configured: Bool
    @Environment(AppModel.self) private var model
    var body: some View {
        let check = model.toolCheck["graphify"]
        Section("Graphify") {
            Toggle("Map the code with graphify for this project's cards", isOn: Binding(
                get: { model.step9(project).graphify ?? true },
                set: { on in var n = model.step9(project); n.graphify = on ? nil : false; model.setStep9(project, n) }))
            if let check, model.toolLooksFine(check) {
                Caption(text: (check == "works" ? "graphify found." : "graphify \(check) found.") + " Applies to new cards.")
            } else if let check {
                Text("Needs graphify installed: \(check). Cards build without it meanwhile.").font(.callout).foregroundStyle(Color.amber)
                Caption(text: "Applies to new cards.")
            } else {
                Caption(text: "Needs graphify installed: check it in Advanced. Applies to new cards.")
            }
            if !configured {
                Text("No effect until: bash specs/step-9/apply.sh graphify-on").font(.callout).foregroundStyle(Color.amber).textSelection(.enabled)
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
            return true
        }
    }
}

private let notBusiness = "Not a dispatcher business: these don't reach the dispatcher."

private struct ProjectDispatcherSection: View {
    let project: String
    let business: Bool
    @Environment(AppModel.self) private var model
    var body: some View {
        Section("Dispatcher") {
            OptionalCount(title: "Cards at once (WIP)", value: model.step9(project).wip, range: 1...20, start: 2) { model.projectSetting(project, \.wip).wrappedValue = $0 }
                .disabled(!business)
            Caption(text: business ? "Applies to new cards." : notBusiness)
        }
    }
}

/// Step 10: a project Add project… registered can leave the dispatcher; its cards, vault and repos stay.
private struct StopBuildingSection: View {
    let project: String
    @Environment(AppModel.self) private var model
    @State private var asking = false

    var body: some View {
        Section("Building") {
            Button("Stop building…", role: .destructive) { asking = true }
                .disabled(model.sample)
                .help(model.sample ? "Sample board: nothing is registered for real" : "Takes its business and repos out of the dispatcher")
                .accessibilityLabel("Stop building \(project)")
            Caption(text: "Agents stop taking new \(project) cards: its business and repos leave the dispatcher. Cards, vault and repos stay.")
        }
        .confirmationDialog("Stop building \(project)?", isPresented: $asking) {
            Button("Stop building", role: .destructive) { model.stopBuilding(project) }
            Button("Keep building", role: .cancel) {}
        } message: {
            Text("Its business and repos are taken out of the dispatcher overrides. Cards on the board, the vault and the repos stay; Add project… can register it again.")
        }
    }
}

private struct ProjectModelsSection: View {
    let project: String
    let business: Bool
    @Environment(AppModel.self) private var model

    var body: some View {
        let overrides = model.step9(project).models ?? [:]
        Section("Models for this project") {
            ForEach(ModelRole.allCases, id: \.self) { role in
                PickRow(label: role.settingsTitle, pick: overrides[role.rawValue],
                        unset: "Default: \(Providers.summary(model.appSettings.models[role]))", setTitle: "Override",
                        template: model.appSettings.models[role] ?? ModelPick(provider: "claudeAgent", model: "sonnet"),
                        clear: "Use default", stacked: true) { p in save(role, p) }
                .disabled(role.isDispatcher && !business)
            }
            if !business { Caption(text: "Builder, verifier, decider: \(notBusiness)") }
            Caption(text: "Applies to new cards. A verifier is never put on its author's provider.")
        }
    }

    private func save(_ role: ModelRole, _ p: ModelPick?) -> Bool {
        var n = model.step9(project)
        var m = n.models ?? [:]
        m[role.rawValue] = p
        n.models = m.isEmpty ? nil : m
        return model.setStep9(project, n).isEmpty
    }
}

private struct UrgencySection: View {
    let project: String
    @Environment(AppModel.self) private var model
    var body: some View {
        let factor = model.step9(project).nudgeFactor ?? 1
        Section("Nudges") {
            Picker("Urgency", selection: Binding(get: { factor }, set: { f in
                var n = model.step9(project); n.nudgeFactor = f == 1 ? nil : f; model.setStep9(project, n)
            })) {
                Text("Twice as urgent").tag(0.5)
                Text("Normal").tag(1.0)
                Text("Half as urgent").tag(2.0)
                if ![0.5, 1.0, 2.0].contains(factor) { Text("Custom ×\(String(format: "%g", factor))").tag(factor) }
            }
        }
    }
}

// MARK: - Dispatcher

private struct DispatcherTab: View {
    @Environment(AppModel.self) private var model
    @State private var applied = true
    @State private var repos: [String] = []

    var body: some View {
        Form {
            if !applied { OverridesBanner() }
            SettingsProblems()
            Section("Reviews") {
                TriState(title: "The reviewer fixes what it finds", value: model.setting(\.reviewerFixes), unset: "Default (On)")
                Caption(text: "On by default. On: the reviewer commits a fix for each finding it can fix, and the builder checks only those fixes, once each way; what it can't fix goes to the builder as today. Every repo. Cards already in review switch at their next review.")
            }
            if repos.isEmpty {
                Section { Caption(text: "No repos yet: they come from the dispatcher's config.json.") }
            }
            ForEach(repos, id: \.self) { RepoSection(repo: $0) }
            Section { Caption(text: "Applies to new cards.") }
        }
        .settingsForm(width: 720, height: 640)
        .onAppear {
            applied = model.overridesApplied
            repos = model.settingsRepos
        }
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
                        clear: "Use default", stacked: true) { p in
                    var m = (model.appSettings.repos[repo] ?? RepoSettings()).models
                    m[role.rawValue] = p
                    return model.saveRepo(repo, \.models, m)
                }
            }
        }
    }
}

// MARK: - Advanced

// MARK: - iPad (CF-207)

/// Tailscale Serve in front of CherryAgent's loopback port, and the iPads paired with it.
private struct IPadTab: View {
    @Environment(AppModel.self) private var model
    @State private var setup = IPadSetup()
    @AppStorage(IPadKeys.port) private var port = IPadKeys.defaultPort
    @State private var newName = ""

    var body: some View {
        Form {
            tailscaleSection
            serveSection
            devicesSection
            if let message = setup.message { Section { Text(message).font(.callout) } }
        }
        .settingsForm(width: 600, height: 680)
        .task {
            guard !model.sample else { return }
            await setup.refresh()
            await setup.checkPort(port)
            await setup.loadDevices(store: model.store)
        }
        // The pairing string is shown once; leaving the tab drops it.
        .onDisappear { setup.dismissPairing() }
        .onChange(of: port) { setup.portEdited() }
    }

    private var tailscaleSection: some View {
        Section("Tailscale") {
            switch setup.cli {
            case .found(let path): LabeledContent("Command-line tool") { Text(path).font(.callout.monospaced()).textSelection(.enabled) }
            case .both:
                Text("Both the App Store and the standalone Tailscale are installed. Running both can break Tailscale's network extension: uninstall one.")
                    .foregroundStyle(Color.amber).fixedSize(horizontal: false, vertical: true)
            case .none: Text("Tailscale is not installed. Install it from the App Store or tailscale.com, then log in.").foregroundStyle(Color.amber)
            }
            if setup.cli.path != nil {
                if let problem = setup.statusProblem {
                    Text(problem).foregroundStyle(Color.amber)
                } else if let s = setup.status {
                    LabeledContent("Running") { Text(s.running ? "Yes" : "No").foregroundStyle(s.running ? Color.primary : Color.amber) }
                    LabeledContent("MagicDNS") { Text(s.magicDNS ? "On" : "Off").foregroundStyle(s.magicDNS ? Color.primary : Color.amber) }
                    if !s.dnsName.isEmpty {
                        LabeledContent("This Mac's tailnet name") { Text(s.dnsName).textSelection(.enabled) }
                        Caption(text: "Turning on HTTPS publishes this name and your tailnet's DNS name to a public certificate log. Rename the Mac in Tailscale first if the name says more than you want public.")
                        Link("Open the admin console's DNS page", destination: TailscaleSetup.adminDNSPage)
                    }
                    if let url = s.serveURL {
                        LabeledContent("HTTPS address") { Text(url.absoluteString).textSelection(.enabled) }
                    } else {
                        Caption(text: "No HTTPS address yet: turn on MagicDNS and HTTPS certificates on the admin console's DNS page.")
                    }
                }
            }
            Button("Check again") {
                Task {
                    await setup.refresh()
                    await setup.checkPort(port)
                    await setup.loadDevices(store: model.store)
                }
            }
        }
    }

    private var serveSection: some View {
        Section("Share with iPad") {
            LabeledContent("CherryAgent port") {
                TextField("Port", value: $port, format: .number.grouping(.never)).labelsHidden().frame(width: 90)
                    .onSubmit { Task { await setup.checkPort(port) } }
                    .foregroundStyle(TailscaleSetup.port(String(port)) == nil ? Color.amber : Color.primary)
            }
            LabeledContent("127.0.0.1:\(String(port))") {
                HStack {
                    Text(portLine).foregroundStyle(portState == .silent || TailscaleSetup.port(String(port)) == nil ? Color.amber : .secondary)
                    Button("Check again") { Task { await setup.checkPort(port) } }
                        .disabled(portState == .checking || TailscaleSetup.port(String(port)) == nil)
                }
            }
            if portState == .silent {
                Caption(text: "Add this to the CherryAgent LaunchAgent's ProgramArguments, then restart CherryAgent:")
                Text(TailscaleSetup.remotePortLine(port: port)).font(.body.monospaced()).textSelection(.enabled)
            }
            // The name that HTTPS makes public is shown right before the button that turns it on.
            if let s = setup.status, !s.dnsName.isEmpty {
                Caption(text: "Sharing serves this Mac as \(s.dnsName) over HTTPS. HTTPS for your tailnet publishes this name to a public certificate log.")
            }
            HStack {
                Button("Share with iPad") { Task { await setup.share(port: port) } }
                    .disabled(setup.busy || model.sample || !canShare)
                Button("Stop sharing") { Task { await setup.stopSharing() } }
                    .disabled(setup.busy || model.sample || setup.cli.path == nil)
            }
            if !canShare && setup.cli.path != nil {
                Caption(text: "Share with iPad needs Tailscale running, this Mac's tailnet name shown above, HTTPS on for your tailnet, and a port from 1 to 65535.")
            }
            Caption(text: "Runs tailscale serve in the background on https port 443, in front of http://127.0.0.1:\(String(port)). Only devices on your tailnet can reach it.")
        }
    }

    private var portState: IPadSetup.PortState { setup.portState(for: port) }

    /// Only once the name and its warning are on screen, and Tailscale has a certificate name for this Mac.
    private var canShare: Bool {
        guard setup.cli.path != nil, let s = setup.status, s.running, !s.dnsName.isEmpty, s.serveURL != nil else { return false }
        return TailscaleSetup.port(String(port)) != nil
    }

    private var portLine: String {
        if TailscaleSetup.port(String(port)) == nil { return "Not a port" }
        switch portState {
        case .unknown: return "Not checked"
        case .checking: return "Checking"
        case .answers: return "Something answers on this port"
        case .silent: return "Nothing answers"
        }
    }

    private var devicesSection: some View {
        Section("iPads") {
            if let problem = setup.devicesProblem {
                Text(problem).foregroundStyle(Color.amber).fixedSize(horizontal: false, vertical: true)
                Button("Try again") { Task { await setup.loadDevices(store: model.store) } }.disabled(setup.busy)
            }
            ForEach(setup.devices) { d in
                LabeledContent(d.name) {
                    HStack {
                        Text(d.lastSeen.map { "Seen \(shortDate($0))" } ?? "Not seen yet").font(.callout).foregroundStyle(.secondary)
                        Button("Remove") { Task { await setup.removeDevice(d.name, store: model.store) } }
                            .disabled(setup.busy).accessibilityLabel("Remove \(d.name)")
                    }
                }
            }
            if let pairing = setup.pairing {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Pairing string for \(pairing.name). It is shown only now.").font(.callout.bold())
                    Text(pairing.text).font(.caption.monospaced()).textSelection(.enabled).lineLimit(3)
                    HStack {
                        Button("Copy") { setup.copyPairing() }
                        Button("Done") { setup.dismissPairing() }
                    }
                }
            } else {
                HStack {
                    TextField("iPad name", text: $newName)
                    Button("Add an iPad") {
                        let name = newName.trimmingCharacters(in: .whitespaces)
                        Task { await setup.addDevice(name: name, store: model.store); if setup.pairing != nil { newName = "" } }
                    }
                    .disabled(setup.busy || model.sample || newName.trimmingCharacters(in: .whitespaces).isEmpty || !onCherryStore || setup.status?.serveURL == nil)
                }
                Caption(text: "Copy the string on this Mac and paste it in Cherry Flow on the iPad; Universal Clipboard carries it over.")
            }
        }
    }

    private var onCherryStore: Bool { if case .cherry = model.store { true } else { false } }

    private func shortDate(_ iso: String) -> String {
        guard let date = ISO8601DateFormatter().date(from: iso) else { return iso }
        return date.formatted(date: .abbreviated, time: .shortened)
    }
}

private struct AdvancedTab: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        Form {
            SettingsProblems()
            BuildSection()
            T3Section()
            VaultSyncSection()
            PathsSection()
            UpkeepSection()
        }
        .settingsForm(width: 600, height: 680)
        .task { if model.toolCheck.isEmpty && !model.sample { await model.checkTools() } }
    }
}

private struct T3Section: View {
    @Environment(AppModel.self) private var model
    @State private var connecting = false
    var body: some View {
        Section("T3 Code") {
            Text(model.t3.problem ?? "Connected, read-only").foregroundStyle(model.t3.problem == nil ? Color.primary : Color.amber)
            Button(connecting ? "Connecting" : "Connect T3") { connecting = true; Task { await model.connectT3(); connecting = false } }
                .disabled(connecting || model.sample)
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
                Button(checking ? "Checking" : "Check") { checking = true; Task { await model.checkTools(); checking = false } }
                    .disabled(checking || model.sample)
                if checking { Working() }
            }
            ForEach(model.toolCheck.keys.sorted(), id: \.self) { name in
                let value = model.toolCheck[name] ?? ""
                LabeledContent(name) {
                    Text(value).foregroundStyle(model.toolLooksFine(value) ? Color.secondary : Color.amber).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func path(_ name: String, _ value: String?, unset: String, _ key: WritableKeyPath<AppSettings, String?>) -> some View {
        HStack {
            CommitField(title: name, value: value ?? "", prompt: unset) { t in model.saveSetting(key, t.isEmpty ? nil : t) }
            Button("Choose…") { if let url = chooseTool("Choose \(name)") { _ = model.saveSetting(key, url.path) } }
                .accessibilityLabel("Choose the \(name) program")
        }
    }
}

private struct UpkeepSection: View {
    @Environment(AppModel.self) private var model
    /// Backups kept when the tab opened: going below it deletes older backups at the next daily backup.
    @State private var keptBefore: Int?
    var body: some View {
        let u = model.appSettings.upkeep
        Section("Upkeep") {
            Stepper(value: model.setting(\.upkeep.backupsKept), in: 1...60) {
                LabeledContent("Backups kept") { Text("\(u.backupsKept)").monospacedDigit() }
            }
            .onAppear { if keptBefore == nil { keptBefore = u.backupsKept } }
            if let keptBefore, u.backupsKept < keptBefore {
                Text("Older backups beyond \(u.backupsKept) are deleted at the next daily backup.").font(.callout).foregroundStyle(Color.amber)
            }
            Stepper(value: model.setting(\.upkeep.featureFilesDays), in: 1...365) {
                LabeledContent("Remove feature drafts' files after") { Text("\(u.featureFilesDays) days").monospacedDigit() }
            }
            Picker("Interviewer questions", selection: model.setting(\.upkeep.interviewBudget)) {
                Text("Automatic").tag(Int?.none)
                ForEach(3...15, id: \.self) { n in Text("\(n)").tag(Int?.some(n)) }
            }
            Caption(text: "Automatic asks 4, 7 or 10 questions by the feature's size. Applies to new cards.")
        }
    }
}

/// Step 13: which commit this copy of the app was built from, and whether main has moved since.
private struct BuildSection: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        Section("This build") {
            Text(model.builtCommit.map { "Built from \(String($0.prefix(7)))" } ?? "Built without scripts/build-app.sh: the commit is not known").textSelection(.enabled)
            if model.buildIsStale { Text("main has newer commits. Quit Cherry Flow and run bash scripts/build-app.sh --open in the cherry-flow folder.").foregroundStyle(Color.amber) }
            Caption(text: "scripts/build-app.sh writes the commit into the app. The app compares it with main every 5 minutes.")
        }
    }
}
