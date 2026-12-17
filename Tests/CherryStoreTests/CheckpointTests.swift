import Foundation
import Testing
@testable import CherryStore

// CF-363: the agent truncates the WAL at least once an hour. The clock is passed in. Every sample is invented.

private let noon = Date(timeIntervalSince1970: 1_796_731_200)
private final class Lines: @unchecked Sendable {
    private let lock = NSLock(); private var all: [String] = []
    func add(_ s: String) { lock.lock(); all.append(s); lock.unlock() }
    var list: [String] { lock.lock(); defer { lock.unlock() }; return all }
}
private func walSize(_ db: URL) -> Int {
    ((try? FileManager.default.attributesOfItem(atPath: db.path + "-wal"))?[.size] as? NSNumber)?.intValue ?? 0
}

@Suite struct CheckpointTests {
    @Test("T29 hourly WAL checkpoint") func hourly() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("cf-wal-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let db = folder.appendingPathComponent("cards.sqlite")
        let store = try Store(path: db.path, now: { noon })
        let lines = Lines()
        let keeper = Housekeeping(store: store, backups: folder.appendingPathComponent("Backups"), keep: { 14 }, start: noon, log: lines.add)
        try store.db.exec("CREATE TABLE scratch(x TEXT); INSERT INTO scratch VALUES ('an invented row');")
        #expect(walSize(db) > 0)

        keeper.tick(now: noon.addingTimeInterval(30 * 60))
        #expect(!lines.list.contains("wal checkpoint"))
        #expect(walSize(db) > 0)

        keeper.tick(now: noon.addingTimeInterval(61 * 60))
        #expect(lines.list.filter { $0 == "wal checkpoint" }.count == 1)
        #expect(walSize(db) == 0)

        keeper.tick(now: noon.addingTimeInterval(62 * 60)) // not again within the hour
        #expect(lines.list.filter { $0 == "wal checkpoint" }.count == 1)
        keeper.tick(now: noon.addingTimeInterval(122 * 60))
        #expect(lines.list.filter { $0 == "wal checkpoint" }.count == 2)
    }

    @Test("T29 the start backs up once, then once an hour, as before") func backups() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("cf-wal-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = try Store(path: folder.appendingPathComponent("cards.sqlite").path, now: { noon })
        let lines = Lines()
        let keeper = Housekeeping(store: store, backups: folder.appendingPathComponent("Backups"), keep: { 14 }, start: noon, log: lines.add)
        keeper.backUp(now: noon)
        #expect(lines.list.filter { $0.hasPrefix("backup cherry-flow-") }.count == 1)
        keeper.tick(now: noon.addingTimeInterval(86_400 + 61 * 60)) // next day: a new file
        #expect(lines.list.filter { $0.hasPrefix("backup cherry-flow-") }.count == 2)
    }
}
