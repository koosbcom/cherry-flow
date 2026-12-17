import Foundation

// CF-400: how a Mac notification shows while the app runs. The app plays its own attention sound once per event
// (`AttentionSoundBook`), so a notification never asks for one: there is no field for it here.

/// Where a notification shows: as a banner, in Notification Center's list, or both.
public struct NotificationShow: Equatable, Sendable {
    public var banner: Bool
    public var list: Bool
    public init(banner: Bool, list: Bool) { self.banner = banner; self.list = list }
}

/// Someone looking at Cherry Flow sees decisions and stuck tasks there, so those only go to the list; the rest show a banner.
public func notificationOptions(kind: Alert.Kind?, appActive: Bool) -> NotificationShow {
    let seen = appActive && (kind == .decision || kind == .stuck)
    return NotificationShow(banner: !seen, list: true)
}
