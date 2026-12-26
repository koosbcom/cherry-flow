import CherryCore
import SwiftUI

// CF-602: the first run's generating and preview steps, and "Your idea" on the Overview. Every tap goes through
// AppModel+FirstRunPreview18.swift; the text lives in FirstRunPreview.xcstrings.

/// The generating and preview steps. Opening the step picks up where it was left (S2, S3); leaving it stops the AI.
struct FirstRunPreviewStep: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Group {
            if model.firstRunState?.step == .preview {
                FirstRunPreviewScreen()
            } else {
                FirstRunGeneratingScreen()
            }
        }
        .onAppear { model.openFirstRunPreviewStep() }
        .onDisappear { model.leaveFirstRunPreviewStep() }
    }
}

/// "Build for real" (CF-603): only on a Mac with a dispatcher and Cherry Flow's own board (S5). Confirmed, it makes the
/// private repository and the project and opens New Feature; a failure shows a plain sentence with Try again.
struct FirstRunPreviewActions: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let ui = model.buildForReal18
        let confirming = Binding(get: { model.buildForReal18.confirming }, set: { model.buildForReal18.confirming = $0 })
        Group {
            if model.buildForRealShown {
                HStack(spacing: 10) {
                    if ui.running {
                        ProgressView().controlSize(.small)
                        Text("Getting everything ready…", tableName: "FirstRunBuild", bundle: .cherry).foregroundStyle(.secondary)
                    } else if let failure = ui.failure {
                        Text(verbatim: model.buildForRealMessage(failure)).foregroundStyle(.yellow).lineLimit(3).frame(maxWidth: 320, alignment: .trailing)
                        Button { model.buildForReal() } label: { Text("Try again", tableName: "FirstRunBuild", bundle: .cherry) }
                            .buttonStyle(.glass)
                    } else {
                        Button { model.buildForReal18.confirming = true } label: {
                            Label(String(localized: "Build for real", table: "FirstRunBuild", bundle: .cherry), systemImage: "hammer")
                        }
                        .buttonStyle(.glassProminent)
                        .disabled(model.firstRunPreview18.running)
                    }
                }
            }
        }
        .onAppear { model.checkBuildForReal() }
        .confirmationDialog(Text("Build it for real?", tableName: "FirstRunBuild", bundle: .cherry), isPresented: confirming) {
            Button { model.buildForReal() } label: { Text("Build for real", tableName: "FirstRunBuild", bundle: .cherry) }
            Button(role: .cancel) {} label: { Text("Cancel", tableName: "FirstRunBuild", bundle: .cherry) }
        } message: {
            Text("Cherry Flow makes a new private repository for your idea on your GitHub account, where only you can see it, and adds it as a project. Then it opens the planning of your idea with these screens attached. Nothing is built until you say so.", tableName: "FirstRunBuild", bundle: .cherry)
        }
    }
}

/// The plain sentence for a change that did not go through, or nil. The preview is as it was; pressing Change tries again.
private func firstRunChangeMessage(failure: PreviewFailure?, problem: FirstRunPreviewProblem?) -> String? {
    if failure == .timedOut {
        return String(localized: "The change took too long, so it stopped. Your screens are as they were.", table: "FirstRunPreview", bundle: .cherry)
    }
    return firstRunPreviewMessage(failure: failure, problem: problem)
}

/// The plain sentence for a failure, or nil when there is none.
private func firstRunPreviewMessage(failure: PreviewFailure?, problem: FirstRunPreviewProblem?) -> String? {
    switch problem {
    case .noAI: return String(localized: "Go back and pick the AI that will draw your screens.", table: "FirstRunPreview", bundle: .cherry)
    case .unreadable: return String(localized: "Your screens could not be opened. Check that the Mac has free space.", table: "FirstRunPreview", bundle: .cherry)
    case .notKept: return String(localized: "Your screens could not be kept. Check that the Mac has free space.", table: "FirstRunPreview", bundle: .cherry)
    case nil: break
    }
    switch failure {
    case .noConnection: return String(localized: "The AI could not be reached. Check the internet connection and try again.", table: "FirstRunPreview", bundle: .cherry)
    case .quota: return String(localized: "The AI has reached its limit for now. Wait a little and try again.", table: "FirstRunPreview", bundle: .cherry)
    case .timedOut: return String(localized: "This took too long, so it stopped. Try again to go on from where it was.", table: "FirstRunPreview", bundle: .cherry)
    case .invalidResponse: return String(localized: "The screens did not come out right. Try again.", table: "FirstRunPreview", bundle: .cherry)
    case nil: return nil
    }
}

// MARK: Generating

/// "Creating screen 2 of 5…", the screens ready so far, Cancel, and Try again after a failure.
private struct FirstRunGeneratingScreen: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let ui = model.firstRunPreview18
        let message = firstRunPreviewMessage(failure: ui.failure, problem: ui.problem)
        VStack(spacing: 24) {
            VStack(spacing: 8) {
                Text(verbatim: title(ui, message: message)).font(.system(size: 28, weight: .bold)).multilineTextAlignment(.center)
                if ui.running {
                    Text("This usually takes a few minutes.", tableName: "FirstRunPreview", bundle: .cherry)
                        .font(.title3).foregroundStyle(.secondary)
                }
            }
            if ui.running { ProgressView().controlSize(.large) }
            if !ui.ready.isEmpty, let folder = ui.folder {
                ScrollView(.horizontal) {
                    HStack(alignment: .top, spacing: 14) {
                        ForEach(ui.ready, id: \.file) { screen in
                            FirstRunThumbnail(folder: folder, screen: screen, phone: model.firstRunState?.kind == .phone)
                        }
                    }
                    .padding(.horizontal, 4)
                }
                .scrollIndicators(.hidden)
            }
            if ui.running {
                Button { model.cancelFirstRunGeneration() } label: { Text("Cancel", tableName: "FirstRunPreview", bundle: .cherry).padding(.horizontal, 12) }
                    .buttonStyle(.glass)
            } else if ui.problem != .noAI, message != nil || ui.stopped {
                Button { model.retryFirstRunGeneration() } label: {
                    Text("Try again", tableName: "FirstRunPreview", bundle: .cherry).font(.title3.weight(.semibold)).padding(.horizontal, 20).padding(.vertical, 4)
                }
                .buttonStyle(.glassProminent)
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func title(_ ui: FirstRunPreviewUIState, message: String?) -> String {
        if let message { return message }
        if ui.stopped { return String(localized: "Stopped. The screens made so far are kept.", table: "FirstRunPreview", bundle: .cherry) }
        guard let total = ui.total else { return String(localized: "Getting your screens ready…", table: "FirstRunPreview", bundle: .cherry) }
        let next = min(ui.ready.count + 1, total)
        return String(localized: "Creating screen \(next) of \(total)…", table: "FirstRunPreview", bundle: .cherry)
    }
}

/// One ready screen, small and not clickable, with its title.
private struct FirstRunThumbnail: View {
    let folder: URL
    let screen: PreviewScreen
    let phone: Bool

    var body: some View {
        let size = phone ? CGSize(width: 117, height: 253) : CGSize(width: 192, height: 120)
        VStack(spacing: 8) {
            PreviewWebView(folder: folder, file: folder.appendingPathComponent(screen.file), zoom: phone ? 0.3 : 0.15)
                .frame(width: size.width, height: size.height)
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(.white.opacity(0.25), lineWidth: 1) }
                .allowsHitTesting(false)
            Text(verbatim: screen.title).font(.caption).foregroundStyle(.secondary).lineLimit(1).frame(width: size.width)
        }
    }
}

// MARK: Preview

/// The clickable preview, "What do you want to change?" with Change, and Undo, Keep and Start over.
private struct FirstRunPreviewScreen: View {
    @Environment(AppModel.self) private var model
    @State private var confirmRestart = false

    var body: some View {
        let ui = model.firstRunPreview18
        let message = firstRunChangeMessage(failure: ui.failure, problem: ui.problem)
        let request = Binding(get: { model.firstRunPreview18.request }, set: { model.firstRunPreview18.request = $0 })
        VStack(spacing: 16) {
            FirstRunPreviewArea()
            if ui.editing && ui.running {
                HStack(spacing: 12) {
                    ProgressView().controlSize(.small)
                    Text("Changing your screens…", tableName: "FirstRunPreview", bundle: .cherry)
                    Button { model.cancelFirstRunGeneration() } label: { Text("Cancel", tableName: "FirstRunPreview", bundle: .cherry) }
                        .buttonStyle(.glass)
                }
            } else if let message {
                // The preview is as it was and the request is still in the field: Change tries it again.
                Text(verbatim: message).foregroundStyle(.yellow).multilineTextAlignment(.center)
            } else if ui.stopped {
                Text("The change was stopped. Your screens are as they were.", tableName: "FirstRunPreview", bundle: .cherry)
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 10) {
                TextField(String(localized: "What do you want to change?", table: "FirstRunPreview", bundle: .cherry), text: request)
                    .textFieldStyle(.plain)
                    .padding(10)
                    .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
                    .disabled(ui.running) // the request stays as sent while the change runs
                    .onSubmit(change)
                Button(action: change) { Text("Change", tableName: "FirstRunPreview", bundle: .cherry).padding(.horizontal, 8) }
                    .buttonStyle(.glassProminent)
                    .disabled(ui.running || ui.request.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            HStack(spacing: 10) {
                Button { model.undoFirstRunPreview() } label: { Label(String(localized: "Undo", table: "FirstRunPreview", bundle: .cherry), systemImage: "arrow.uturn.backward") }
                    .buttonStyle(.glass)
                    .disabled(!model.firstRunPreviewCanUndo)
                Button { model.keepFirstRunPreview() } label: {
                    if model.firstRunPreviewKept {
                        Label(String(localized: "Kept", table: "FirstRunPreview", bundle: .cherry), systemImage: "checkmark")
                    } else {
                        Label(String(localized: "Keep", table: "FirstRunPreview", bundle: .cherry), systemImage: "tray.and.arrow.down")
                    }
                }
                .buttonStyle(.glass)
                .disabled(!model.firstRunPreviewCanKeep)
                Spacer()
                FirstRunPreviewActions()
                Button { confirmRestart = true } label: { Label(String(localized: "Start over", table: "FirstRunPreview", bundle: .cherry), systemImage: "arrow.counterclockwise") }
                    .buttonStyle(.glass)
                    .disabled(ui.running)
            }
        }
        .confirmationDialog(Text("Start over?", tableName: "FirstRunPreview", bundle: .cherry), isPresented: $confirmRestart) {
            Button(role: .destructive) { model.restartFirstRunPreview() } label: { Text("Start over", tableName: "FirstRunPreview", bundle: .cherry) }
            Button(role: .cancel) {} label: { Text("Cancel", tableName: "FirstRunPreview", bundle: .cherry) }
        } message: {
            Text("Every version of your screens is deleted, the kept one too. Your answers stay.", tableName: "FirstRunPreview", bundle: .cherry)
        }
    }

    private func change() {
        model.changeFirstRunPreview()
    }
}

/// The shown version: a phone app in a simple phone frame of 390 × 844 points that shrinks evenly to fit, a site across the
/// whole area. The frame has no text and no device artwork (decided 2026-12-25).
private struct FirstRunPreviewArea: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if let version = model.firstRunShownVersion, let history = model.firstRunPreview18.history {
            let folder = history.folder(of: version)
            if let entry = previewEntryScreen(in: folder) {
                area(folder: folder, file: folder.appendingPathComponent(entry.file)).id(version) // a new version opens at its first screen
            } else {
                // Nothing in this version passes the check: say so, and Undo or Start over below get out of it.
                Text("This version has no screen to show. Undo it, or start over.", tableName: "FirstRunPreview", bundle: .cherry)
                    .font(.title3).foregroundStyle(.yellow).multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        } else {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func area(folder: URL, file: URL) -> some View {
        Group {
            if model.firstRunState?.kind == .phone {
                FirstRunPhoneFrame(folder: folder, file: file)
            } else {
                PreviewWebView(folder: folder, file: file)
                    .clipShape(RoundedRectangle(cornerRadius: 14))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct FirstRunPhoneFrame: View {
    let folder: URL
    let file: URL

    private static let screen = CGSize(width: 390, height: 844)
    private static let bezel: CGFloat = 12

    var body: some View {
        GeometryReader { space in
            let outer = CGSize(width: Self.screen.width + 2 * Self.bezel, height: Self.screen.height + 2 * Self.bezel)
            let scale = min(1, space.size.width / outer.width, space.size.height / outer.height)
            // The web view stays 390 × 844 points; the whole frame around it scales evenly about its center.
            PreviewWebView(folder: folder, file: file)
                .frame(width: Self.screen.width, height: Self.screen.height)
                .clipShape(RoundedRectangle(cornerRadius: 40))
                .padding(Self.bezel)
                .overlay { RoundedRectangle(cornerRadius: 40 + Self.bezel).strokeBorder(.white.opacity(0.4), lineWidth: 1.5 / scale) }
                .frame(width: outer.width, height: outer.height)
                .scaleEffect(scale, anchor: .center)
                .frame(width: space.size.width, height: space.size.height)
        }
    }
}

// MARK: Overview

/// "Your idea" on the Overview, once the first run reached the preview: opens it as it was (S2).
struct FirstRunIdeaCard: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "sparkles").font(.system(size: 17, weight: .semibold)).foregroundStyle(Color.cherryLight).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("Your idea", tableName: "FirstRunPreview", bundle: .cherry).font(.system(size: 15, weight: .semibold))
                if let idea = model.firstRunState?.idea, !idea.isEmpty {
                    Text(verbatim: idea).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            Button { model.openFirstRunIdea() } label: { Text("Open", tableName: "FirstRunPreview", bundle: .cherry) }.buttonStyle(.glass)
        }
        .padding(.horizontal, 18).padding(.vertical, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
    }
}
