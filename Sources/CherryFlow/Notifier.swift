import AppKit
import CherryCore
import UserNotifications

/// Shows what the watcher found as Mac notifications.
@MainActor
final class Notifier: NSObject, UNUserNotificationCenterDelegate {
    /// Called when the user clicks one, with its kind and card.
    var clicked: (CherryCore.Alert.Kind, String?) -> Void = { _, _ in }
    /// Called when macOS refuses one.
    var failed: (String) -> Void = { _ in }
    private let center = UNUserNotificationCenter.current()

    func start() {
        center.delegate = self
        Task { _ = try? await center.requestAuthorization(options: [.alert, .sound]) }
    }

    /// Nil when notifications are allowed.
    func problem() async -> String? {
        switch await center.notificationSettings().authorizationStatus {
        case .denied: String(localized: "macOS does not allow Cherry Flow to send notifications", table: "Alerts", bundle: .cherry)
        case .notDetermined: String(localized: "macOS has not asked you yet", table: "Alerts", bundle: .cherry)
        default: nil
        }
    }

    func show(_ alert: CherryCore.Alert) {
        let content = UNMutableNotificationContent()
        content.title = alert.title
        content.body = alert.body
        content.sound = nil // CF-397, CF-400: the app plays its own attention sound, once per event (`AppModel.announce`)
        content.userInfo = ["kind": alert.kind.rawValue, "card": alert.card ?? ""]
        let request = UNNotificationRequest(identifier: alert.id, content: content, trigger: nil)
        Task {
            do { try await center.add(request) } catch { failed(String(localized: "A notification could not be shown: \(error.localizedDescription)", table: "Alerts", bundle: .cherry)) }
        }
    }

    func remove(_ ids: [String]) {
        guard !ids.isEmpty else { return }
        center.removeDeliveredNotifications(withIdentifiers: ids)
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification, withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void) {
        let kind = (notification.request.content.userInfo["kind"] as? String).flatMap(CherryCore.Alert.Kind.init(rawValue:))
        DispatchQueue.main.async {
            // CF-400: never a sound here; the app plays its own, once, when the event is found.
            let show = notificationOptions(kind: kind, appActive: NSApp.isActive)
            var options: UNNotificationPresentationOptions = []
            if show.banner { options.insert(.banner) }
            if show.list { options.insert(.list) }
            done(options)
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse, withCompletionHandler done: @escaping () -> Void) {
        let info = response.notification.request.content.userInfo
        let kind = (info["kind"] as? String).flatMap(CherryCore.Alert.Kind.init(rawValue:)) ?? .dispatcher, card = info["card"] as? String
        DispatchQueue.main.async {
            MainActor.assumeIsolated { self.clicked(kind, card?.isEmpty == false ? card : nil) }
            done()
        }
    }
}
