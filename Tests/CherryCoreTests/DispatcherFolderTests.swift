import Foundation
import Testing
@testable import CherryCore

/// A home made under the temp folder, with Cherry Flow's dispatcher folder in it. The real ~ is never touched.
private struct FakeHome {
    let home: URL
    let standard: URL
    init() throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("dispatcher-folder-\(UUID().uuidString)")
        standard = home.appendingPathComponent("Library/Application Support/Cherry Flow/dispatcher")
        try FileManager.default.createDirectory(at: standard, withIntermediateDirectories: true)
    }
    /// A symlink at `path` (under home) that points at `target`.
    func link(_ path: String, to target: URL) throws -> URL {
        let at = home.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: at.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: at, withDestinationURL: target)
        return at
    }
    func remove() { try? FileManager.default.removeItem(at: home) }
}

@Suite struct DispatcherFolderTests {
    @Test("T1 no stored folder uses Cherry Flow's dispatcher folder") func noStoredFolder() throws {
        let fake = try FakeHome(); defer { fake.remove() }
        let r = DispatcherFolder.resolve(stored: nil, home: fake.home)
        #expect(r.folder == fake.standard.path && r.rewrite == false)
    }

    @Test("T2 a stored symlink to the standard folder is switched to the real path") func symlinkSwitched() throws {
        let fake = try FakeHome(); defer { fake.remove() }
        let old = try fake.link("OldBot/scripts/dispatcher", to: fake.standard)
        let r = DispatcherFolder.resolve(stored: old.path, home: fake.home)
        #expect(r.folder == DispatcherFolder.standard(home: fake.home) && r.rewrite == true)
        #expect(r.folder == fake.standard.path)
    }

    @Test("T3 a stored real folder elsewhere stays") func realFolderStays() throws {
        let fake = try FakeHome(); defer { fake.remove() }
        let mine = fake.home.appendingPathComponent("my-dispatcher")
        try FileManager.default.createDirectory(at: mine, withIntermediateDirectories: true)
        let r = DispatcherFolder.resolve(stored: mine.path, home: fake.home)
        #expect(r.folder == mine.path && r.rewrite == false)
    }

    @Test("T4 a stored folder that does not exist stays") func missingFolderStays() throws {
        let fake = try FakeHome(); defer { fake.remove() }
        let gone = fake.home.appendingPathComponent("nowhere/dispatcher").path
        let r = DispatcherFolder.resolve(stored: gone, home: fake.home)
        #expect(r.folder == gone && r.rewrite == false)
    }

    @Test("T5 the standard folder stored stays and is not rewritten") func standardStays() throws {
        let fake = try FakeHome(); defer { fake.remove() }
        let standard = DispatcherFolder.standard(home: fake.home)
        let r = DispatcherFolder.resolve(stored: standard, home: fake.home)
        #expect(r.folder == standard && r.rewrite == false)
        // Not even when the disk can't be read.
        let blind = DispatcherFolder.resolve(stored: standard, home: fake.home, realPath: { _ in nil })
        #expect(blind.folder == standard && blind.rewrite == false)
    }

    @Test("T6 a symlink to an unrelated folder stays") func unrelatedSymlinkStays() throws {
        let fake = try FakeHome(); defer { fake.remove() }
        let other = fake.home.appendingPathComponent("elsewhere")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        let old = try fake.link("OldBot/scripts/dispatcher", to: other)
        let r = DispatcherFolder.resolve(stored: old.path, home: fake.home)
        #expect(r.folder == old.path && r.rewrite == false)
    }

    @Test("T7 standard keeps the spaces in Application Support and Cherry Flow") func standardKeepsSpaces() {
        let home = URL(fileURLWithPath: "/Users/someone")
        #expect(DispatcherFolder.standard(home: home) == "/Users/someone/Library/Application Support/Cherry Flow/dispatcher")
    }

    @Test("T7b a stored path with ~/ or a trailing slash that leads to the standard folder is switched") func tildeAndSlash() throws {
        let fake = try FakeHome(); defer { fake.remove() }
        let standard = DispatcherFolder.standard(home: fake.home)
        let old = try fake.link("OldBot/scripts/dispatcher", to: fake.standard)
        for stored in ["~/Library/Application Support/Cherry Flow/dispatcher", standard + "/", "~/OldBot/scripts/dispatcher/", old.path + "/"] {
            let r = DispatcherFolder.resolve(stored: stored, home: fake.home)
            #expect(r.folder == standard && r.rewrite == true, "\(stored)")
        }
    }
}
