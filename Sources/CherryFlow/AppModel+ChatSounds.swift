import AppKit
import CherryCore

// CF-356: the chat's two sounds. `chatSoundCues` (CherryCore, tested) decides; this file only plays the bundled files.

extension AppModel {
    /// Plays what the change from `old` to the chat now earns: the send sound for a new question, the receive sound for an answer.
    /// CF-399: the chat switch and the mute for everything both silence it.
    func playChatSounds(from old: ChatSession) {
        for cue in chatSoundCues(from: old.turnMarks, to: chat.turnMarks, prefs: soundPrefs) {
            ChatSoundPlayer.play(cue)
        }
    }
}

/// Plays the bundled chat sounds through `SoundPlayer`.
@MainActor
enum ChatSoundPlayer {
    static func play(_ cue: ChatSoundCue) { SoundPlayer.play(resource: cue.resource) }
}

/// CF-399: plays any bundled `.wav` by name. Each sound is loaded once and kept for the life of the app: an `NSSound`
/// let go while it plays can crash in its dealloc (seen on macOS 14), so none is ever made per event.
@MainActor
enum SoundPlayer {
    private static var loaded: [String: NSSound] = [:]

    /// Plays the sound from its start. A missing file plays nothing.
    static func play(resource: String) {
        guard let sound = sound(resource) else { return }
        sound.stop() // a quick second play restarts the sound instead of being lost
        sound.play()
    }

    private static func sound(_ resource: String) -> NSSound? {
        if let sound = loaded[resource] { return sound }
        guard let url = Bundle.cherry.url(forResource: resource, withExtension: "wav"),
              let sound = NSSound(contentsOf: url, byReference: true) else { return nil }
        loaded[resource] = sound
        return sound
    }
}
