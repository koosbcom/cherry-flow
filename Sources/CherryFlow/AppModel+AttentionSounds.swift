import CherryCore

// CF-399: playing the attention sounds. `AttentionSoundBook.cues` (CherryCore, tested) already applied the switches
// and the mute for everything, so this file plays what it is given and never filters again.

extension AppModel {
    /// CF-400: shows each alert without a sound and plays the sounds the book gives, once per new event. The phases let a
    /// card that reaches done play even when no alert came with it.
    func announce(_ alerts: [CherryCore.Alert], phases: [String: Phase]? = nil) {
        for alert in alerts { notifier?.show(alert) }
        playAttention(soundBook.cues(alerts: alerts, phases: phases, prefs: soundPrefs))
    }

    /// Plays the attention sounds CherryCore decided on, in order.
    func playAttention(_ cues: [AttentionSoundCue]) {
        for cue in cues { SoundPlayer.play(resource: cue.resource) }
    }

    /// The ▶ button: plays the sound whatever the switches or the mute say, so it can be heard before it is switched on.
    func previewSound(_ resource: String) {
        SoundPlayer.play(resource: resource)
    }
}
