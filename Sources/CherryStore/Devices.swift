import Foundation
import CherryCore
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// One row of devices.json. Only the token's SHA-256 is kept; the token itself is shown once, when the device is added.
public struct Device: Codable, Equatable, Sendable {
    public var name: String
    public var tokenHash: String
    public var created: Date
    public var lastSeen: Date?
}

/// The iPads that may reach CherryAgent, one bearer token each, in `<folder>/devices.json` (0600, folder 0700).
/// Several processes share the file (the agent, the CLI, the Mac app), so reads notice a file another one rewrote.
public final class Devices: @unchecked Sendable {
    public let file: URL
    private let folder: URL
    private let now: () -> Date
    private let lock = NSLock()
    private var cached: [Device] = []
    private var seen: Stamp?

    /// What tells us the file changed: a rewrite is a rename, so a new inode, and usually a new date or size too.
    private struct Stamp: Equatable { var inode: UInt64; var modified: Date; var size: UInt64 }

    public init(folder: URL, now: @escaping () -> Date = Date.init) {
        self.folder = folder; self.file = folder.appendingPathComponent("devices.json"); self.now = now
    }

    /// Adds a device and returns its token: 32 random bytes, base64url. The only time the token is seen.
    public func add(name: String) throws -> String {
        let name = try Devices.checked(name)
        return try change { rows in
            guard !rows.contains(where: { $0.name == name }) else { throw StoreError.notAllowed("There is already a device called \(name). Remove it first to give it a new token.") }
            var rng = SystemRandomNumberGenerator()
            let token = base64URL(Data((0..<32).map { _ in UInt8.random(in: 0...255, using: &rng) }))
            rows.append(Device(name: name, tokenHash: Devices.hash(token), created: now(), lastSeen: nil))
            return token
        }
    }

    public func remove(name: String) throws {
        let name = try Devices.checked(name)
        try change { rows in
            guard let i = rows.firstIndex(where: { $0.name == name }) else { throw StoreError.notAllowed("There is no device called \(name).") }
            rows.remove(at: i)
        }
    }

    public func list() throws -> [Device] {
        lock.lock(); defer { lock.unlock() }
        return try fresh()
    }

    /// The device this token belongs to, or nil. Every row is compared, in constant time, so timing tells nothing.
    public func device(forToken token: String) throws -> Device? {
        lock.lock(); defer { lock.unlock() }
        let want = Array(PureSHA256.hash(Data(token.utf8)))
        var found: Device?
        for row in try fresh() {
            guard let have = Devices.bytes(hex: row.tokenHash), have.count == want.count else { continue }
            var diff: UInt8 = 0
            for i in 0..<want.count { diff |= want[i] ^ have[i] }
            if diff == 0 && !token.isEmpty { found = row }
        }
        return found
    }

    /// Records that the device was just heard from.
    public func touch(name: String) throws {
        let name = try Devices.checked(name)
        try change { rows in
            guard let i = rows.firstIndex(where: { $0.name == name }) else { throw StoreError.notAllowed("There is no device called \(name).") }
            rows[i].lastSeen = now()
        }
    }

    /// Follows symlinks, so a support folder reached through a link is judged by the real folder.
    static func mode(_ path: String) -> Int? {
        var st = stat()
        guard stat(path, &st) == 0 else { return nil }
        return Int(st.st_mode) & 0o777
    }

    static func hash(_ token: String) -> String { PureSHA256.hash(Data(token.utf8)).map { String(format: "%02x", $0) }.joined() }

    static func checked(_ name: String) throws -> String {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 60, !name.contains(where: \.isNewline) else { throw StoreError.notAllowed("Name the device in up to 60 characters, on one line.") }
        return name
    }

    private static func bytes(hex: String) -> [UInt8]? {
        let chars = Array(hex.utf8)
        guard chars.count % 2 == 0 else { return nil }
        var out: [UInt8] = []
        for i in stride(from: 0, to: chars.count, by: 2) {
            guard let b = UInt8(String(decoding: chars[i...i + 1], as: UTF8.self), radix: 16) else { return nil }
            out.append(b)
        }
        return out
    }

    // MARK: file

    private static let encoder: JSONEncoder = { let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; e.outputFormatting = [.prettyPrinted, .sortedKeys]; return e }()
    private static let decoder: JSONDecoder = { let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d }()

    private func stamp() -> Stamp? {
        guard let a = try? FileManager.default.attributesOfItem(atPath: file.path) else { return nil }
        return Stamp(inode: (a[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0, modified: a[.modificationDate] as? Date ?? .distantPast, size: (a[.size] as? NSNumber)?.uint64Value ?? 0)
    }

    /// The rows as the file has them now. Re-reads only when the file changed since the last read. Call with the lock held.
    private func fresh() throws -> [Device] {
        // No file means no devices, whatever was read before: a deleted file must not come back from the cache.
        guard let s = stamp() else { cached = []; seen = nil; return [] }
        if s == seen { return cached }
        let data = try Data(contentsOf: file)
        do { cached = try Devices.decoder.decode([Device].self, from: data) } catch { throw StoreError.notAllowed("\(file.path) is not a list of devices.") }
        seen = s
        return cached
    }

    /// Read, change, write back under a lock on the folder, so two processes adding at once both land.
    @discardableResult private func change<T>(_ body: (inout [Device]) throws -> T) throws -> T {
        lock.lock(); defer { lock.unlock() }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        guard chmod(folder.path, 0o700) == 0, Devices.mode(folder.path) == 0o700 else { throw StoreError.notAllowed("Could not make \(folder.path) private (0700).") }
        let lockFD = open(folder.appendingPathComponent("devices.lock").path, O_CREAT | O_RDWR, 0o600)
        guard lockFD >= 0 else { throw StoreError.notAllowed("Could not lock \(folder.path).") }
        defer { _ = sysClose(lockFD) } // closing drops the lock
        // Without the lock, two writers could each drop the other's device.
        var locked = flock(lockFD, LOCK_EX)
        while locked != 0 && errno == EINTR { locked = flock(lockFD, LOCK_EX) }
        guard locked == 0 else { throw StoreError.notAllowed("Could not lock \(folder.path).") }
        seen = nil // another process may have written within the same second and size
        var rows = try fresh()
        let result = try body(&rows)
        let temp = folder.appendingPathComponent(".devices-\(UUID().uuidString).json")
        guard FileManager.default.createFile(atPath: temp.path, contents: try Devices.encoder.encode(rows), attributes: [.posixPermissions: 0o600]) else {
            throw StoreError.notAllowed("Could not write \(temp.path).")
        }
        guard chmod(temp.path, 0o600) == 0, Devices.mode(temp.path) == 0o600 else { unlink(temp.path); throw StoreError.notAllowed("Could not make \(temp.path) private (0600).") }
        guard rename(temp.path, file.path) == 0 else { unlink(temp.path); throw StoreError.notAllowed("Could not replace \(file.path).") }
        cached = rows; seen = stamp()
        return result
    }
}

/// SHA-256 in plain Swift, so the agent hashes the same way on the Mac and on Linux (FIPS 180-4).
public enum PureSHA256 {
    private static let k: [UInt32] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
        0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
        0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
        0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
        0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
        0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
        0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
    ]

    public static func hash(_ data: Data) -> [UInt8] {
        var h: [UInt32] = [0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19]
        var message = [UInt8](data)
        let bits = UInt64(message.count) * 8
        message.append(0x80)
        while message.count % 64 != 56 { message.append(0) }
        for i in (0..<8).reversed() { message.append(UInt8(truncatingIfNeeded: bits >> (UInt64(i) * 8))) }
        func rotr(_ x: UInt32, _ n: UInt32) -> UInt32 { (x >> n) | (x << (32 - n)) }
        var w = [UInt32](repeating: 0, count: 64)
        for chunk in stride(from: 0, to: message.count, by: 64) {
            for i in 0..<16 {
                let j = chunk + i * 4
                w[i] = UInt32(message[j]) << 24 | UInt32(message[j + 1]) << 16 | UInt32(message[j + 2]) << 8 | UInt32(message[j + 3])
            }
            for i in 16..<64 {
                let s0 = rotr(w[i - 15], 7) ^ rotr(w[i - 15], 18) ^ (w[i - 15] >> 3)
                let s1 = rotr(w[i - 2], 17) ^ rotr(w[i - 2], 19) ^ (w[i - 2] >> 10)
                w[i] = w[i - 16] &+ s0 &+ w[i - 7] &+ s1
            }
            var (a, b, c, d, e, f, g, hh) = (h[0], h[1], h[2], h[3], h[4], h[5], h[6], h[7])
            for i in 0..<64 {
                let t1 = hh &+ (rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25)) &+ ((e & f) ^ (~e & g)) &+ k[i] &+ w[i]
                let t2 = (rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22)) &+ ((a & b) ^ (a & c) ^ (b & c))
                (hh, g, f, e, d, c, b, a) = (g, f, e, d &+ t1, c, b, a, t1 &+ t2)
            }
            for (i, v) in [a, b, c, d, e, f, g, hh].enumerated() { h[i] = h[i] &+ v }
        }
        return h.flatMap { v in (0..<4).map { UInt8(truncatingIfNeeded: v >> (24 - UInt32($0) * 8)) } }
    }
}
