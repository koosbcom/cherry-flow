import AppKit
import CherryCore
import ServiceManagement
import SwiftUI
import UniformTypeIdentifiers

struct MenuPanel: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let all = model.allDecisions, stuck = model.snapshot.stuck().count
        VStack(alignment: .leading, spacing: 16) {
            Text(!model.loaded ? "The board has not been read" : all.isEmpty ? "Nothing needs you" : all.count == 1 ? "1 decision needs you" : "\(all.count) decisions need you").font(.system(size: 22, weight: .semibold))
            if let d = all.first { next(d) }
            AnswersOnTheirWay()
            ForEach(model.problems, id: \.self) { Text($0).font(.system(size: 13)).foregroundStyle(Color.amber).fixedSize(horizontal: false, vertical: true) }
            if model.loaded { VStack(spacing: 10) {
                row("Running", "\(model.snapshot.running().count)")
                row("Stuck", "\(stuck)").foregroundStyle(stuck > 0 ? Color.amber : Color.white)
                row("Median time to complete", model.cycles[""].map { duration($0.median) } ?? "None yet")
            } }
            HStack {
                Button { show() } label: { Text("Open Cherry Flow").frame(maxWidth: .infinity).padding(.vertical, 3) }.buttonStyle(.glass)
                Button("Quit") { NSApp.terminate(nil) }.buttonStyle(.glass)
            }
            .controlSize(.large)
        }
        .foregroundStyle(.white)
        .padding(20)
        .frame(width: 380)
    }

    private func next(_ d: Decision) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text(d.card?.project ?? "").font(.system(size: 13, weight: .semibold))
                if let c = d.card, let topic = c.topic { TopicTag(project: c.project, topic: topic) }
            }
            Text(d.question).font(.system(size: 16, weight: .semibold)).lineLimit(3).fixedSize(horizontal: false, vertical: true)
            if let r = d.recommended, d.offers(r) {
                Button { model.choose(r, for: d) } label: {
                    VStack(alignment: .leading, spacing: 1) { Text("Recommended").font(.system(size: 12)); Text(r.label).font(.system(size: 15, weight: .semibold)).lineLimit(2).multilineTextAlignment(.leading) }
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 14).padding(.vertical, 10)
                }
                .buttonStyle(CherryButton(radius: 15))
            }
            Button { model.pickedGroup = nil; model.pickedDecision = d.card?.id; model.project = nil; model.screen = .decisions; show() } label: { Text("See all options").padding(.horizontal, 14).frame(maxWidth: .infinity, minHeight: 38, alignment: .leading) }
                .buttonStyle(SoftButton(radius: 15, base: 0.1))
        }
        .padding(14)
        .background(Color.white.opacity(0.06), in: .rect(cornerRadius: 20))
    }

    private func row(_ name: String, _ value: String) -> some View { HStack { Text(name); Spacer(); Text(value).fontWeight(.semibold).monospacedDigit() } }

    private func show() { model.showWindow() }
}

struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var choosing = false
    @State private var connecting = false
    @State private var atLogin = SMAppService.mainApp.status == .enabled
    @State private var loginNote: String?

    var body: some View {
        Form {
            Section("Dispatcher folder") {
                Text(model.folder).textSelection(.enabled)
                Button("Choose folder") { choosing = true }
                Text("Cherry Flow only reads from it.").font(.callout).foregroundStyle(.secondary)
            }
            Section("Notifications") {
                Text(model.notificationProblem ?? "Allowed").foregroundStyle(model.notificationProblem == nil ? Color.primary : Color.amber)
                HStack {
                    Button("Send a test") { model.testNotification() }
                    Button("Open System Settings") { model.open(URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension")!) }
                }
                Text("New decisions, stuck agents, a dispatcher that stopped and a full disk. They only arrive while Cherry Flow runs.").font(.callout).foregroundStyle(.secondary)
                Toggle("Open at login, in the menu bar only", isOn: Binding(get: { atLogin }, set: setLogin)).disabled(model.sample)
                if let loginNote { Text(loginNote).font(.callout).foregroundStyle(Color.amber) }
            }
            .task { await model.checkNotifications(); readLogin() }
            Section("Project vaults") {
                Text("Each project's notes live in ~/Documents/Cherry Flow Vaults and are pushed to a private GitHub repo every 5 minutes.").font(.callout).foregroundStyle(.secondary)
                ForEach(model.vaultStatus, id: \.project) { v in
                    HStack(spacing: 10) {
                        Text(v.project).frame(width: 110, alignment: .leading)
                        Text(vaultLine(v)).font(.callout).foregroundStyle(v.conflict || v.problem != nil ? Color.amber : .secondary).lineLimit(2)
                        Spacer()
                        if v.repo == nil { Button("Create private repo…") { model.offerRepoAgain(v.project) } }
                        Button("Open") { model.open(URL(string: "obsidian://open?path=" + (v.folder.path.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""))!) }
                    }
                }
                if model.vaultStatus.isEmpty { Text("No vault yet: one is made for a project at its first event.").font(.callout).foregroundStyle(.secondary) }
            }
            Section("Stages per project") {
                ForEach(model.knownProjects, id: \.self) { p in StageDefaults(project: p) }
                Text("New features start with these stages; you can change them in the interview. Each stage waits for your approval.").font(.callout).foregroundStyle(.secondary)
            }
            Section("T3 Code") {
                Text(model.t3.problem ?? "Connected, read-only").foregroundStyle(model.t3.problem == nil ? Color.primary : Color.amber)
                Button(connecting ? "Connecting" : "Connect T3") { connecting = true; Task { await model.connectT3(); connecting = false } }.disabled(connecting)
                Text("Creates a read-only access token in T3, valid for 90 days, and keeps it in your Keychain.").font(.callout).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: 520)
        .fileImporter(isPresented: $choosing, allowedContentTypes: [UTType.folder]) { result in if case .success(let url) = result { model.folder = url.path } }
    }
    private func vaultLine(_ v: VaultProjectStatus) -> String {
        if v.conflict { return "Conflict with GitHub: resolve it in the folder" }
        if let p = v.problem { return p }
        let repo = v.repo.map { "private ✓ \($0)" } ?? "local only"
        return v.pending > 0 ? "\(repo) · \(v.pending) waiting" : repo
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

/// Step 8: a project's default stages and its environments.
private struct StageDefaults: View {
    let project: String
    @Environment(AppModel.self) private var model

    var body: some View {
        let s = model.projectSettings(project)
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 14) {
                Text(project).frame(width: 110, alignment: .leading)
                ForEach(StageKind.allCases, id: \.self) { k in
                    Toggle(k.rawValue, isOn: Binding(get: { s.stages.contains(k) }, set: { on in var n = s; if on { n.stages.insert(k) } else { n.stages.remove(k) }; model.setProjectSettings(project, n) }))
                }
            }
            HStack(spacing: 8) {
                TextField("Dev name (staging)", text: Binding(get: { s.devName ?? "" }, set: { var n = s; n.devName = $0.isEmpty ? nil : $0; model.setProjectSettings(project, n) }))
                TextField("Dev URL", text: Binding(get: { s.devURL ?? "" }, set: { var n = s; n.devURL = $0.isEmpty ? nil : $0; model.setProjectSettings(project, n) }))
                TextField("Prod URL", text: Binding(get: { s.prodURL ?? "" }, set: { var n = s; n.prodURL = $0.isEmpty ? nil : $0; model.setProjectSettings(project, n) }))
                TextField("Vault owner", text: Binding(get: { s.vaultOwner ?? "" }, set: { var n = s; n.vaultOwner = $0.isEmpty ? nil : $0; model.setProjectSettings(project, n) })).frame(width: 110)
            }
            .textFieldStyle(.roundedBorder).font(.callout)
        }
    }
}
