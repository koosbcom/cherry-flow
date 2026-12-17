import CherryCore
import Foundation

// CF-371 (D17): once a day the app asks GitHub, through the user's gh, for a release newer than appVersion. The Overview
// then shows "Cherry Flow <tag> is available", which can be closed until a newer tag comes out.

extension AppModel {
    /// UserDefaults keys: when gh was last asked, the release it offered (tag and page, as JSON), and the tag whose line
    /// was closed.
    static let updateCheckedAtKey = "updateCheckedAt"
    static let updateOfferKey = "updateOffer"
    static let dismissedUpdateTagKey = "dismissedUpdateTag"

    /// The release to tell him about: the one found today, else the one kept from an earlier check while it is still newer
    /// than this build, so a restart doesn't hide it until the next day's check.
    var updateOffer: UpdateOffer? {
        if let offer = update17.offer { return offer }
        guard let data = UserDefaults.standard.data(forKey: Self.updateOfferKey),
              let kept = try? JSONDecoder().decode(UpdateOffer.self, from: data), UpdateCheck.isReleasePage(kept.url),
              let offered = SemVer(kept.tag), let current = SemVer(appVersion), offered > current else { return nil }
        return kept
    }

    /// The Overview line: an offer not closed for its tag.
    var updateLineShows: Bool {
        CherryCore.updateLineShows(offer: updateOffer,
                                   dismissedTag: update17.dismissedTag ?? UserDefaults.standard.string(forKey: Self.dismissedUpdateTagKey))
    }

    /// Closes the line until a release newer than this one is offered. The daily check keeps running.
    func dismissUpdateLine() {
        guard let tag = updateOffer?.tag else { return }
        UserDefaults.standard.set(tag, forKey: Self.dismissedUpdateTagKey)
        update17.dismissedTag = tag
    }

    /// Asks gh at most once a day, off the main actor. A failed look says nothing and changes nothing kept; a list with
    /// nothing newer clears the kept offer. A clock set back starts the day again without an extra look.
    func checkForUpdate(now: Date = Date()) {
        guard !sample, !update17.running else { return }
        switch dailyCheck(now: now, last: UserDefaults.standard.object(forKey: Self.updateCheckedAtKey) as? Date) {
        case .wait: return
        case .clockMovedBack: UserDefaults.standard.set(now, forKey: Self.updateCheckedAtKey); return
        case .run: UserDefaults.standard.set(now, forKey: Self.updateCheckedAtKey)
        }
        update17.running = true
        let runner = AppModel.toolRunner
        Task.detached {
            let found = await UpdateCheck.lookup(runner: runner, current: appVersion)
            await MainActor.run {
                self.update17.running = false
                switch found {
                case .failed: break
                case .upToDate:
                    self.update17.offer = nil
                    UserDefaults.standard.removeObject(forKey: Self.updateOfferKey)
                case .offer(let offer):
                    self.update17.offer = offer
                    UserDefaults.standard.set(try? JSONEncoder().encode(offer), forKey: Self.updateOfferKey)
                }
            }
        }
    }
}

/// What CF-371 keeps between looks.
struct Update17State {
    /// The release found by this run's check.
    var offer: UpdateOffer?
    /// The tag the line was closed for this run; the observed copy of the UserDefaults value, so the view redraws.
    var dismissedTag: String?
    var running = false
}
