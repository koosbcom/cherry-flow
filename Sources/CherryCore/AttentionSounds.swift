import Foundation

// CF-397: which event plays which attention sound. The app plays what `AttentionSoundBook.cues` returns and shows its
// notifications without a sound, so the sound follows the event once and never each time a notification is shown again.

/// A sound the app plays when something needs attention.
public enum AttentionSoundCue: String, Equatable, Hashable, Sendable, CaseIterable, Codable {
    case decision
    case approval
    case done
    case error

    /// The file in the app's resources, without its extension.
    public var resource: String { "attention-\(rawValue)" }
}

/// The sound an alert earns, or nil for a reminder (`nudge-…`) or the test notification, which are not new events.
/// A card waiting in the dispatcher's `approval` phase comes as a `.decision` alert, so it plays the decision sound too.
public func attentionCue(for alert: Alert) -> AttentionSoundCue? {
    if alert.id.hasPrefix("nudge-") || alert.id == "test" { return nil }
    switch alert.kind {
    case .decision, .plan: return .decision
    case .deliverable: return .approval
    case .stuck, .dispatcher, .disk: return .error
    }
}

/// What may play: a switch per attention sound, one for the chat, and one that mutes everything. All on by default.
public struct SoundPreferences: Codable, Equatable, Sendable {
    public var allMuted = false
    public var chatOn = true
    public var decisionOn = true
    public var approvalOn = true
    public var doneOn = true
    public var errorOn = true

    public init() {}

    /// The switch of one attention sound.
    public subscript(cue: AttentionSoundCue) -> Bool {
        get {
            switch cue {
            case .decision: decisionOn
            case .approval: approvalOn
            case .done: doneOn
            case .error: errorOn
            }
        }
        set {
            switch cue {
            case .decision: decisionOn = newValue
            case .approval: approvalOn = newValue
            case .done: doneOn = newValue
            case .error: errorOn = newValue
            }
        }
    }

    /// The cue plays: its switch is on and nothing is muted.
    public func plays(_ cue: AttentionSoundCue) -> Bool { !allMuted && self[cue] }

    /// The defaults key that mutes every sound.
    public static let allMutedKey = "soundsAllMuted"
    /// The defaults key of one attention sound's switch.
    public static func key(_ cue: AttentionSoundCue) -> String { "attentionSound.\(cue.rawValue)" }

    /// Reads the saved switches; a missing one is on. The chat keeps its older key, `chatSoundsMuted`, upside down,
    /// so a chat muted before this stays muted.
    public static func load(from defaults: UserDefaults) -> SoundPreferences {
        var prefs = SoundPreferences()
        prefs.allMuted = defaults.bool(forKey: allMutedKey)
        prefs.chatOn = !defaults.bool(forKey: chatSoundsMutedKey)
        for cue in AttentionSoundCue.allCases {
            prefs[cue] = defaults.object(forKey: key(cue)) as? Bool ?? true
        }
        return prefs
    }

    public func save(to defaults: UserDefaults) {
        defaults.set(allMuted, forKey: Self.allMutedKey)
        defaults.set(!chatOn, forKey: chatSoundsMutedKey)
        for cue in AttentionSoundCue.allCases { defaults.set(self[cue], forKey: Self.key(cue)) }
    }
}

/// Remembers which events already earned their sound, so the same one never plays twice.
public struct AttentionSoundBook: Equatable, Sendable {
    private static let limit = 500

    /// `id|title` of each alert already heard, oldest first. A new title under the same id is a new stage.
    private var heard: [String] = []
    private var heardSet: Set<String> = []
    /// Cards already in `.done`. Nil before the first reading of phases.
    private var done: Set<String>?

    public init() {}

    /// The sounds these alerts and phases earn, one per new event, in order. A silenced event still counts as heard,
    /// so switching its sound back on later does not play it late. The first reading of phases only records.
    public mutating func cues(alerts: [Alert], phases: [String: Phase]?, prefs: SoundPreferences) -> [AttentionSoundCue] {
        var cues: [AttentionSoundCue] = []
        for alert in alerts {
            guard let cue = attentionCue(for: alert) else { continue }
            let key = "\(alert.id)|\(alert.title)"
            guard heardSet.insert(key).inserted else { continue }
            heard.append(key)
            if prefs.plays(cue) { cues.append(cue) }
        }
        // Trim only after the whole batch, so an event repeated within one call is still known.
        if heard.count > Self.limit {
            let dropped = heard.count - Self.limit
            heard.prefix(dropped).forEach { heardSet.remove($0) }
            heard.removeFirst(dropped)
        }
        if let phases {
            let nowDone = Set(phases.compactMap { $0.value == .done ? $0.key : nil })
            if let before = done {
                let fresh = nowDone.subtracting(before)
                if prefs.plays(.done) { cues += fresh.sorted().map { _ in .done } }
                done = before.union(nowDone)
            } else {
                done = nowDone
            }
        }
        return cues
    }
}

/// The chat's sounds under the preferences: quiet when the chat is switched off or everything is muted.
public func chatSoundCues(from old: [ChatTurnMark], to new: [ChatTurnMark], prefs: SoundPreferences) -> [ChatSoundCue] {
    chatSoundCues(from: old, to: new, muted: !prefs.chatOn || prefs.allMuted)
}
