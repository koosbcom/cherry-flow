import CherryCore
import SwiftUI

// CF-600: the first run inside the main window, in plain words: the idea, phone app or website, and a look.
// The AI step and the preview are placeholders here; their own cards replace FirstRunAIStepPlaceholder and
// FirstRunPreviewPlaceholder. Every tap goes through AppModel+FirstRun18.swift, which saves it at once.

/// One of the four looks. The id is what FirstRunState keeps; the name is shown.
struct FirstRunLook: Identifiable {
    let id: String
    let name: String
    let colors: [UInt32]

    /// In the order decided on 2026-12-25. Computed, so the names follow the app's language.
    static var all: [FirstRunLook] {
        [
            FirstRunLook(id: "light", name: String(localized: "Light and clean", table: "FirstRun", bundle: .cherry), colors: [0xFFFFFF, 0xF2F4F7, 0x2F6FEB]),
            FirstRunLook(id: "dark", name: String(localized: "Dark and elegant", table: "FirstRun", bundle: .cherry), colors: [0x111418, 0x2A2F36, 0xC9A227]),
            FirstRunLook(id: "colorful", name: String(localized: "Colorful and fun", table: "FirstRun", bundle: .cherry), colors: [0xFF5C8A, 0xFFC83D, 0x3DD6D0]),
            FirstRunLook(id: "nature", name: String(localized: "Nature", table: "FirstRun", bundle: .cherry), colors: [0xF4EFE6, 0x7BA05B, 0x3E6B48]),
        ]
    }
}

private extension Color {
    init(rgb: UInt32) {
        self.init(red: Double((rgb >> 16) & 0xFF) / 255, green: Double((rgb >> 8) & 0xFF) / 255, blue: Double(rgb & 0xFF) / 255)
    }
}

/// The whole window during the first run. Close keeps the answers.
struct FirstRunView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let step = model.firstRunState?.step ?? .idea
        VStack(spacing: 0) {
            HStack {
                if step != .idea {
                    Button { model.firstRunBack() } label: { Label(String(localized: "Back", table: "FirstRun", bundle: .cherry), systemImage: "chevron.left") }
                        .buttonStyle(.glass)
                }
                Spacer()
                Button { model.closeFirstRun() } label: { Label(String(localized: "Close", table: "FirstRun", bundle: .cherry), systemImage: "xmark") }
                    .buttonStyle(.glass)
                    .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 28).padding(.top, 22)
            Spacer(minLength: 20)
            Group {
                switch step {
                case .idea: FirstRunIdeaStep()
                case .kind: FirstRunKindStep()
                case .look: FirstRunLookStep()
                case .ai: FirstRunAIStepPlaceholder()
                case .generating, .preview: FirstRunPreviewPlaceholder()
                }
            }
            .frame(maxWidth: 760)
            .padding(.horizontal, 28)
            Spacer(minLength: 20)
            if model.firstRun18.saveFailed {
                Group {
                    if model.firstRun18.closeWarned {
                        Text("Your answers are still not kept. Close again to leave without them.", tableName: "FirstRun", bundle: .cherry)
                    } else {
                        Text("Your answers could not be kept. Check that the Mac has free space.", tableName: "FirstRun", bundle: .cherry)
                    }
                }
                    .foregroundStyle(.yellow)
                    .padding(.bottom, 22)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .foregroundStyle(.white)
    }
}

private struct FirstRunTitle: View {
    let title: String
    let subtitle: String

    var body: some View {
        VStack(spacing: 8) {
            Text(verbatim: title).font(.system(size: 30, weight: .bold)).multilineTextAlignment(.center)
            Text(verbatim: subtitle).font(.title3).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
    }
}

/// Step 1: the idea, typed or picked from three examples.
private struct FirstRunIdeaStep: View {
    @Environment(AppModel.self) private var model
    @FocusState private var focused: Bool

    private var suggestions: [String] {
        [
            String(localized: "Like Uber, but for horses", table: "FirstRun", bundle: .cherry),
            String(localized: "A shared shopping list for the family", table: "FirstRun", bundle: .cherry),
            String(localized: "Bookings for my hair salon", table: "FirstRun", bundle: .cherry),
        ]
    }

    var body: some View {
        let idea = Binding(get: { model.firstRunState?.idea ?? "" }, set: { model.setFirstRunIdea($0) })
        let empty = idea.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        VStack(spacing: 26) {
            FirstRunTitle(title: String(localized: "What do you want to make?", table: "FirstRun", bundle: .cherry),
                          subtitle: String(localized: "Say it in a few words. You can change it later.", table: "FirstRun", bundle: .cherry))
            TextField(String(localized: "My idea is…", table: "FirstRun", bundle: .cherry), text: idea, axis: .vertical)
                .textFieldStyle(.plain)
                .font(.title2)
                .lineLimit(1...4)
                .padding(16)
                .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 14))
                .focused($focused)
                .onSubmit { model.firstRunContinueFromIdea() }
            VStack(spacing: 10) {
                Text("Or tap an example:", tableName: "FirstRun", bundle: .cherry).foregroundStyle(.secondary)
                HStack(spacing: 10) {
                    ForEach(suggestions, id: \.self) { text in
                        Button { model.setFirstRunIdea(text) } label: { Text(verbatim: text).padding(.vertical, 4) }
                            .buttonStyle(.glass)
                    }
                }
            }
            Button { model.firstRunContinueFromIdea() } label: {
                Text("Continue", tableName: "FirstRun", bundle: .cherry).font(.title3.weight(.semibold)).padding(.horizontal, 24).padding(.vertical, 6)
            }
            .buttonStyle(.glassProminent)
            .disabled(empty)
        }
        .onAppear { focused = true }
    }
}

/// Step 2: phone app or website, two big buttons.
private struct FirstRunKindStep: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(spacing: 30) {
            FirstRunTitle(title: String(localized: "Where will people use it?", table: "FirstRun", bundle: .cherry),
                          subtitle: String(localized: "Pick one. You can change it later.", table: "FirstRun", bundle: .cherry))
            HStack(spacing: 20) {
                choice(.phone, symbol: "iphone", title: String(localized: "Phone app", table: "FirstRun", bundle: .cherry))
                choice(.web, symbol: "globe", title: String(localized: "Website", table: "FirstRun", bundle: .cherry))
            }
        }
    }

    private func choice(_ kind: FirstRunKind, symbol: String, title: String) -> some View {
        let chosen = model.firstRunState?.kind == kind
        return Button { model.chooseFirstRunKind(kind) } label: {
            VStack(spacing: 14) {
                Image(systemName: symbol).font(.system(size: 46)).accessibilityHidden(true)
                Text(verbatim: title).font(.title2.weight(.semibold))
            }
            .frame(width: 240, height: 180)
            .contentShape(RoundedRectangle(cornerRadius: 20))
        }
        .buttonStyle(.plain)
        .background(.white.opacity(chosen ? 0.18 : 0.08), in: RoundedRectangle(cornerRadius: 20))
        .overlay { RoundedRectangle(cornerRadius: 20).strokeBorder(chosen ? Color.white.opacity(0.7) : .clear, lineWidth: 2) }
        .accessibilityAddTraits(chosen ? .isSelected : [])
    }
}

/// Step 3: four looks, each a name and three colors.
private struct FirstRunLookStep: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(spacing: 30) {
            FirstRunTitle(title: String(localized: "Pick a look", table: "FirstRun", bundle: .cherry),
                          subtitle: String(localized: "Colors for your screens. You can change them later.", table: "FirstRun", bundle: .cherry))
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 16), GridItem(.flexible(), spacing: 16)], spacing: 16) {
                ForEach(FirstRunLook.all) { look in card(look) }
            }
        }
    }

    private func card(_ look: FirstRunLook) -> some View {
        let chosen = model.firstRunState?.look == look.id
        return Button { model.chooseFirstRunLook(look.id) } label: {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 8) {
                    ForEach(look.colors, id: \.self) { rgb in
                        Circle().fill(Color(rgb: rgb)).frame(width: 34, height: 34)
                            .overlay { Circle().strokeBorder(.white.opacity(0.25), lineWidth: 1) }
                    }
                }
                .accessibilityHidden(true)
                Text(verbatim: look.name).font(.title3.weight(.semibold))
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(RoundedRectangle(cornerRadius: 18))
        }
        .buttonStyle(.plain)
        .background(.white.opacity(chosen ? 0.18 : 0.08), in: RoundedRectangle(cornerRadius: 18))
        .overlay { RoundedRectangle(cornerRadius: 18).strokeBorder(chosen ? Color.white.opacity(0.7) : .clear, lineWidth: 2) }
        .accessibilityAddTraits(chosen ? .isSelected : [])
    }
}

/// Holds the place of the AI step until its card brings the real screen.
struct FirstRunAIStepPlaceholder: View {
    var body: some View {
        FirstRunTitle(title: String(localized: "Next, pick the AI that will draw your screens", table: "FirstRun", bundle: .cherry),
                      subtitle: String(localized: "This step is on its way.", table: "FirstRun", bundle: .cherry))
    }
}

/// Holds the place of the preview until its card brings the real screen.
struct FirstRunPreviewPlaceholder: View {
    var body: some View {
        FirstRunTitle(title: String(localized: "Your preview will show here", table: "FirstRun", bundle: .cherry),
                      subtitle: String(localized: "This step is on its way.", table: "FirstRun", bundle: .cherry))
    }
}

/// "Continue your idea" on the Overview, when a first run was left half done (S3).
struct FirstRunContinueLine: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "lightbulb").font(.system(size: 17, weight: .semibold)).foregroundStyle(Color.cherryLight).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("Continue your idea", tableName: "FirstRun", bundle: .cherry).font(.system(size: 15, weight: .semibold))
                if let idea = model.firstRunState?.idea, !idea.isEmpty {
                    Text(verbatim: idea).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            Button { model.continueFirstRun() } label: { Text("Continue", tableName: "FirstRun", bundle: .cherry) }.buttonStyle(.glass)
        }
        .padding(.horizontal, 18).padding(.vertical, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
    }
}
