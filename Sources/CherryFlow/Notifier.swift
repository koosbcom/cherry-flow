import AppKit
import CherryCore
import UserNotifications

/// Shows what the watcher found as Mac notifications.
@MainActor
final class Notifier: NSObject, UNUserNotificationCenterDelegate {
    /// Called when the user clicks one, with its kind and card.
    var clicked: (CherryCore.Alert.Kind, String?) -> Void = { _, _ in }
    /// Called when the user clicks the daily Operator summary (CF-646).
    var clickedOperator: () -> Void = {}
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
        content.sound = nil // CF-397: the app plays its own attention sound, once per event
        content.userInfo = ["kind": alert.kind.rawValue, "card": alert.card ?? ""]
        let request = UNNotificationRequest(identifier: alert.id, content: content, trigger: nil)
        Task {
            do { try await center.add(request) } catch { failed(String(localized: "A notification could not be shown: \(error.localizedDescription)", table: "Alerts", bundle: .cherry)) }
        }
    }

    /// CF-646: the daily Operator summary. Its kind is not an `Alert.Kind`, so the click goes to `clickedOperator`.
    func showOperatorDigest(id: String, title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.userInfo = ["kind": Self.operatorKind]
        let request = UNNotificationRequest(identifier: id, content: content, trigger: nil)
        Task {
            do { try await center.add(request) } catch { failed(String(localized: "A notification could not be shown: \(error.localizedDescription)", table: "Alerts", bundle: .cherry)) }
        }
    }

    nonisolated static let operatorKind = "operator-digest"

    func remove(_ ids: [String]) {
        guard !ids.isEmpty else { return }
        center.removeDeliveredNotifications(withIdentifiers: ids)
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification, withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void) {
        let kind = notification.request.content.userInfo["kind"] as? String
        DispatchQueue.main.async {
            // Someone who is looking at Cherry Flow sees decisions and stuck tasks there.
            let seen = NSApp.isActive && (kind == "decision" || kind == "stuck")
            done(seen ? [.list] : [.banner, .list, .sound])
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse, withCompletionHandler done: @escaping () -> Void) {
        let info = response.notification.request.content.userInfo
        if info["kind"] as? String == Self.operatorKind {
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self.clickedOperator() }
                done()
            }
            return
        }
        let kind = (info["kind"] as? String).flatMap(CherryCore.Alert.Kind.init(rawValue:)) ?? .dispatcher, card = info["card"] as? String
        DispatchQueue.main.async {
            MainActor.assumeIsolated { self.clicked(kind, card?.isEmpty == false ? card : nil) }
            done()
        }
    }
}
