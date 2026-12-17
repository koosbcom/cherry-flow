import Foundation

// CF-399: the one place the sound switches live. The chat's button and the Settings switch both write `prefs` here
// (through `AppModel.soundPrefs`), so they can never disagree the way a separate `@AppStorage` would.

/// The saved sound preferences: loaded once, saved on every change.
public final class SoundPreferencesStore {
    private let defaults: UserDefaults

    public var prefs: SoundPreferences {
        didSet { prefs.save(to: defaults) }
    }

    public init(defaults: UserDefaults) {
        self.defaults = defaults
        prefs = SoundPreferences.load(from: defaults)
    }

    /// The chat's mute, the same switch as `prefs.chatOn` seen the other way round.
    public var chatMuted: Bool {
        get { !prefs.chatOn }
        set { prefs.chatOn = !newValue }
    }

    /// What ▶ plays for the chat row: each chat sound in turn.
    public func previewResources(chat cues: [ChatSoundCue]) -> [String] { cues.map(\.resource) }

    /// What ▶ plays for one attention sound.
    public func previewResources(for cue: AttentionSoundCue) -> [String] { [cue.resource] }
}
