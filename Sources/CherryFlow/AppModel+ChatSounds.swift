import AppKit
import CherryCore

// CF-356: the chat's two sounds. `chatSoundCues` (CherryCore, tested) decides; this file only plays the bundled files.

extension AppModel {
    /// Plays what the change from `old` to the chat now earns: the send sound for a new question, the receive sound for an answer.
    func playChatSounds(from old: ChatSession) {
        for cue in chatSoundCues(from: old.turnMarks, to: chat.turnMarks, muted: chatSoundsMuted) {
            ChatSoundPlayer.play(cue)
        }
    }
}

/// Plays the bundled chat sounds with `NSSound`, loaded once each.
@MainActor
enum ChatSoundPlayer {
    private static var loaded: [ChatSoundCue: NSSound] = [:]

    static func play(_ cue: ChatSoundCue) {
        guard let sound = sound(cue) else { return }
        sound.stop() // a quick second send restarts the sound instead of being lost
        sound.play()
    }

    private static func sound(_ cue: ChatSoundCue) -> NSSound? {
        if let sound = loaded[cue] { return sound }
        guard let url = Bundle.cherry.url(forResource: cue.resource, withExtension: "wav"),
              let sound = NSSound(contentsOf: url, byReference: true) else { return nil }
        loaded[cue] = sound
        return sound
    }
}
