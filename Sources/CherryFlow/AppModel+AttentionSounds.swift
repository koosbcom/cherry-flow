import CherryCore

// CF-399: playing the attention sounds. `AttentionSoundBook.cues` (CherryCore, tested) already applied the switches
// and the mute for everything, so this file plays what it is given and never filters again.

extension AppModel {
    /// Plays the attention sounds CherryCore decided on, in order.
    func playAttention(_ cues: [AttentionSoundCue]) {
        for cue in cues { SoundPlayer.play(resource: cue.resource) }
    }

    /// The ▶ button: plays the sound whatever the switches or the mute say, so it can be heard before it is switched on.
    func previewSound(_ resource: String) {
        SoundPlayer.play(resource: resource)
    }
}
