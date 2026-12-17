import CherryCore
import Foundation

// CF-371 (D17): once a day the app asks GitHub, through the user's gh, for a release newer than appVersion. The Overview
// then shows "Cherry Flow <tag> is available", which can be closed until a newer tag comes out.

extension AppModel {
    /// UserDefaults keys: when gh was last asked, the tag it offered, and the tag whose line was closed.
    static let updateCheckedAtKey = "updateCheckedAt"
    static let updateOfferTagKey = "updateOfferTag"
    static let dismissedUpdateTagKey = "dismissedUpdateTag"

    /// The GitHub repo whose releases are checked, `owner/name`, written by build-app.sh from the clone's origin. A build
    /// without it (`swift run`) checks nothing.
    var releaseRepo: String? {
        (Bundle.main.object(forInfoDictionaryKey: "CherryFlowGitHubRepo") as? String).flatMap { UpdateCheck.isRepo($0) ? $0 : nil }
    }

    /// The release to tell him about: the one found today, else the one kept from an earlier check while it is still newer
    /// than this build, so a restart doesn't hide it until the next day's check.
    var updateOffer: UpdateOffer? {
        if let offer = update17.offer { return offer }
        guard let repo = releaseRepo, let tag = UserDefaults.standard.string(forKey: Self.updateOfferTagKey), let offered = SemVer(tag),
              let current = SemVer(appVersion), offered > current, let url = UpdateCheck.pageURL(repo: repo, tag: tag) else { return nil }
        return UpdateOffer(tag: tag, url: url)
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

    /// Asks gh at most once a day, off the main actor. Failures say nothing and wait for the next day.
    func checkForUpdate(now: Date = Date()) {
        guard !sample, !update17.running, let repo = releaseRepo else { return }
        let last = UserDefaults.standard.object(forKey: Self.updateCheckedAtKey) as? Date ?? .distantPast
        guard now.timeIntervalSince(last) >= 24 * 60 * 60 || now < last else { return }
        UserDefaults.standard.set(now, forKey: Self.updateCheckedAtKey)
        update17.running = true
        let runner = AppModel.toolRunner
        Task.detached {
            let offer = await UpdateCheck.check(runner: runner, current: appVersion, repo: repo)
            await MainActor.run {
                self.update17.running = false
                guard let offer else { return }
                self.update17.offer = offer
                UserDefaults.standard.set(offer.tag, forKey: Self.updateOfferTagKey)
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
