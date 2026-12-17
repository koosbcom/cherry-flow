import CherryCore
import SwiftUI

// CF-401: the Sounds section of Settings › General. Every switch reads and writes `model.soundPrefs`, the one store the
// chat's button also uses (CF-399), so nothing here keeps its own copy. ▶ plays a sound whatever the switches say.

struct SoundsSection: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let muted = model.soundPrefs.allMuted
        Section(String(localized: "Sounds", table: "Sounds", bundle: .cherry)) {
            Toggle(String(localized: "Mute all sounds", table: "Sounds", bundle: .cherry), isOn: pref(\.allMuted))
            Group {
                row(String(localized: "A card needs your decision", table: "Sounds", bundle: .cherry), \.decisionOn) { play(.decision) }
                row(String(localized: "A delivery needs your approval", table: "Sounds", bundle: .cherry), \.approvalOn) { play(.approval) }
                row(String(localized: "A card is done or merged", table: "Sounds", bundle: .cherry), \.doneOn) { play(.done) }
                row(String(localized: "Something went wrong", table: "Sounds", bundle: .cherry), \.errorOn) { play(.error) }
                row(String(localized: "Chat", table: "Sounds", bundle: .cherry), \.chatOn) { playChat() }
            }
            .disabled(muted) // greyed out under the mute, but each keeps its value for when the mute goes off
            Caption(Text("Mac notifications still arrive, without a sound.", tableName: "Sounds", bundle: .cherry))
        }
    }

    /// One moment: its switch, then ▶.
    private func row(_ title: String, _ path: WritableKeyPath<SoundPreferences, Bool>, play: @escaping () -> Void) -> some View {
        HStack {
            Toggle(title, isOn: pref(path))
            Button(action: play) { Image(systemName: "play.fill") }
                .buttonStyle(.borderless)
                .accessibilityLabel(Text("Play", tableName: "Sounds", bundle: .cherry))
                .help(Text("Play", tableName: "Sounds", bundle: .cherry))
        }
    }

    /// A switch in `model.soundPrefs`: reading it and writing it both go through the model.
    private func pref(_ path: WritableKeyPath<SoundPreferences, Bool>) -> Binding<Bool> {
        Binding(get: { model.soundPrefs[keyPath: path] }, set: { model.soundPrefs[keyPath: path] = $0 })
    }

    private func play(_ cue: AttentionSoundCue) {
        for resource in model.soundStore.previewResources(for: cue) { model.previewSound(resource) }
    }

    /// The chat row plays the send sound, then the receive sound 0.4 s later, as a question and its answer would.
    private func playChat() {
        let resources = model.soundStore.previewResources(chat: [.sent, .received])
        Task { @MainActor in
            for (i, resource) in resources.enumerated() {
                if i > 0 { try? await Task.sleep(for: .milliseconds(400)) }
                model.previewSound(resource)
            }
        }
    }
}
