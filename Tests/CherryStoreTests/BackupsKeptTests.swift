import CherryCore
import Foundation
import Testing
@testable import CherryStore

// Step 9, part 4: how many daily backups CherryAgent keeps comes from settings.json (`upkeep.backupsKept`), 14 without one.

private let noon = Date(timeIntervalSince1970: 1_796_731_200)
private func temp() throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cf-\(UUID().uuidString.prefix(8))")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

@Suite struct BackupsKeptTests {
    @Test("the count is read from settings.json; missing, unreadable or under one is 14") func count() throws {
        let dir = try temp(), file = dir.appendingPathComponent("settings.json")
        #expect(backupsKept(settings: file) == 14) // no file
        for (text, kept) in [(#"{"upkeep":{"backupsKept":5}}"#, 5), (#"{"upkeep":{"backupsKept":0}}"#, 14), (#"{"upkeep":{"backupsKept":-2}}"#, 14),
                             (#"{"upkeep":{}}"#, 14), (#"{"models":{}}"#, 14), ("not json", 14), (#"{"upkeep":{"backupsKept":"many"}}"#, 14)] {
            try Data(text.utf8).write(to: file)
            #expect(backupsKept(settings: file) == kept, "\(text)")
        }
        var s = AppSettings(); s.upkeep.backupsKept = 30
        try JSONEncoder().encode(s).write(to: file)
        #expect(backupsKept(settings: file) == 30) // as the app writes it
    }

    @Test("a backup keeps the count settings.json asks for") func keeps() throws {
        let dir = try temp(), settings = dir.appendingPathComponent("settings.json")
        try Data(#"{"upkeep":{"backupsKept":3}}"#.utf8).write(to: settings)
        let s = try Store(path: dir.appendingPathComponent("cards.sqlite").path, now: { noon })
        let folder = dir.appendingPathComponent("Backups")
        for day in 0..<5 { try s.backup(into: folder, now: noon.addingTimeInterval(Double(day) * 86_400), keep: backupsKept(settings: settings)) }
        let files = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasSuffix(".sqlite") }.sorted()
        #expect(files == ["cherry-flow-2026-12-10.sqlite", "cherry-flow-2026-12-11.sqlite", "cherry-flow-2026-12-12.sqlite"])
    }
}
