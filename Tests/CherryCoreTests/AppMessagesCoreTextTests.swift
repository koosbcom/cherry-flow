import Foundation
import Testing

// CF-226's Path names only app files (AppModel.swift, Services.swift), so no CherryCore function is this card's to route
// through `coreText`. The card skips the PT: check in that case; this test keeps the reason true if the Path ever grows.
@Suite struct AppMessagesCoreTextTests {
    static let path = AppMessagesLocalizationTests.files

    @Test("CF-226 the Path names no CherryCore file, so no coreText function is checked") func noCoreFiles() {
        #expect(Self.path.allSatisfy { $0.hasPrefix("Sources/CherryFlow/") })
        #expect(!Self.path.contains { $0.hasPrefix("Sources/CherryCore/") })
    }
}
