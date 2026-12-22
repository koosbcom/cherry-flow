import CherryCore
import Foundation

struct StartupSupport: Sendable {
    let colors: TopicColors?
    let calibration: Calibration?
    let outbox: Outbox?
    let following: [FollowedAnswer]?
    let helpers: HelperThreads?
    let watcher: Watcher?

    init(at folder: URL, sample: Bool) {
        func read<T: Decodable>(_ name: String, as type: T.Type) -> T? {
            guard let data = try? Data(contentsOf: folder.appendingPathComponent(name)) else { return nil }
            return try? JSONDecoder().decode(type, from: data)
        }
        colors = read("topic-colors.json", as: TopicColors.self)
        calibration = sample ? nil : read("calibration.json", as: Calibration.self)
        outbox = sample ? nil : read("answers.json", as: Outbox.self)
        following = sample ? nil : read("following.json", as: [FollowedAnswer].self)
        helpers = sample ? nil : read("conversations.json", as: HelperThreads.self)
        watcher = sample ? nil : read("notified.json", as: Watcher.self)
    }
}

struct SampleStartup: Sendable {
    let lists: [TrelloList]
    let dispatcher: DispatcherData
    let t3: T3Activity
    let comments: [String: [TrelloComment]]
    let book: DeliverableBook
    let cards: [FeatureCard]
    let refresh: BoardRefresh
    let presentation: BoardPresentation?

    init(now: Date) {
        (lists, dispatcher, t3, comments) = SampleBoard.make(now: now)
        book = SampleBoard.book(lists: lists, dispatcher: dispatcher, now: now)
        cards = featureCards(lists, dispatcher: dispatcher, features: book.features)
        var refresh = BoardRefresh()
        let inputs = BoardRefreshInputs(lists: lists, dispatcher: dispatcher, activity: t3, comments: comments,
                                        unread: [], repos: nil, features: book.features, resolved: [], verdicts: [:])
        presentation = refresh.refresh(inputs, now: now)
        self.refresh = refresh
    }
}
