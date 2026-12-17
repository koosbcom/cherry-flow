import Foundation
import Testing
@testable import CherryCore

/// CF-400: how a notification shows while the app is open. The app plays its own sound once per event, so none has one.
@Suite struct NotificationOptionsTests {
    private let kinds: [Alert.Kind?] = [.decision, .stuck, .dispatcher, .disk, .deliverable, .plan, nil]

    @Test("CF-400 no case carries a sound") func noSound() {
        for kind in kinds {
            for active in [true, false] {
                // Banner and list are all a notification can ask for: there is no field for a sound.
                #expect(Mirror(reflecting: notificationOptions(kind: kind, appActive: active)).children.map(\.label) == ["banner", "list"])
            }
        }
    }

    @Test("CF-400 decision and stuck go only to the list while the app is in front") func seenInTheApp() {
        for kind in [Alert.Kind.decision, .stuck] {
            #expect(notificationOptions(kind: kind, appActive: true) == NotificationShow(banner: false, list: true))
            #expect(notificationOptions(kind: kind, appActive: false) == NotificationShow(banner: true, list: true))
        }
    }

    @Test("CF-400 every other kind shows a banner") func othersBanner() {
        for kind in [Alert.Kind.dispatcher, .disk, .deliverable, .plan] as [Alert.Kind?] + [nil] {
            for active in [true, false] {
                #expect(notificationOptions(kind: kind, appActive: active) == NotificationShow(banner: true, list: true))
            }
        }
    }
}
