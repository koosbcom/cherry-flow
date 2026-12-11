import Foundation
import Testing
import CherryCore
@testable import CherryStore
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif
#if canImport(CryptoKit)
import CryptoKit
#endif

// Per-device bearer tokens for CherryAgent (spec: specs/step-3b-agent.md). Every sample is invented.

private func tempFolder() throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cf-dev-\(UUID().uuidString.prefix(8))")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}
private func hex(_ bytes: [UInt8]) -> String { bytes.map { String(format: "%02x", $0) }.joined() }
private func mode(_ path: String) throws -> Int? { (try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? NSNumber)?.intValue }

@Suite struct DevicesTests {
    @Test("P1 a device added by one process counts at once in another, and stops counting when removed") func twoInstances() throws {
        let folder = try tempFolder()
        let a = Devices(folder: folder), b = Devices(folder: folder)
        #expect(try b.device(forToken: "nothing-here") == nil) // no file yet
        let token = try a.add(name: "Test iPad")
        #expect(try b.device(forToken: token)?.name == "Test iPad")
        #expect(try b.device(forToken: token + "x") == nil)
        #expect(try b.device(forToken: "") == nil)
        let other = try a.add(name: "Second iPad")
        #expect(try b.device(forToken: other)?.name == "Second iPad")
        try a.remove(name: "Test iPad")
        #expect(try b.device(forToken: token) == nil)
        #expect(try b.device(forToken: other)?.name == "Second iPad")
        #expect(throws: StoreError.self) { try a.add(name: "Second iPad") } // one token per iPad
        #expect(throws: StoreError.self) { try a.remove(name: "Nobody") }
        #expect(throws: StoreError.self) { try a.add(name: "  ") }
    }

    @Test("P1b a deleted devices.json counts as no devices, even in a running instance") func deletedFile() throws {
        let folder = try tempFolder()
        let d = Devices(folder: folder)
        let first = try d.add(name: "Test iPad")
        #expect(try d.device(forToken: first)?.name == "Test iPad")
        try FileManager.default.removeItem(at: d.file)
        #expect(try d.device(forToken: first) == nil)
        let second = try d.add(name: "Other iPad")
        #expect(try d.device(forToken: first) == nil && Devices(folder: folder).device(forToken: first) == nil)
        #expect(try d.device(forToken: second)?.name == "Other iPad")
        #expect(try d.list().map(\.name) == ["Other iPad"])
    }

    @Test("P1c add, remove and touch read a name the same way") func paddedName() throws {
        let d = Devices(folder: try tempFolder())
        let token = try d.add(name: "  Test iPad ")
        try d.touch(name: " Test iPad")
        #expect(try d.device(forToken: token)?.lastSeen != nil)
        try d.remove(name: "  Test iPad ")
        #expect(try d.device(forToken: token) == nil)
    }

    @Test("P2b a support folder reached through a symlink works and the real folder ends 0700") func symlinkedFolder() throws {
        let parent = try tempFolder(), real = parent.appendingPathComponent("real"), link = parent.appendingPathComponent("link")
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        let d = Devices(folder: link)
        let token = try d.add(name: "Test iPad")
        #expect(try d.device(forToken: token)?.name == "Test iPad")
        #expect(try mode(real.path) == 0o700)
    }

    @Test("P2 devices.json is private and holds no token") func fileIsPrivate() throws {
        let parent = try tempFolder(), folder = parent.appendingPathComponent("Cherry Flow")
        let d = Devices(folder: folder)
        let token = try d.add(name: "Test iPad")
        let file = folder.appendingPathComponent("devices.json")
        #expect(try mode(file.path) == 0o600)
        #expect(try mode(folder.path) == 0o700)
        let bytes = try Data(contentsOf: file)
        #expect(bytes.range(of: Data(token.utf8)) == nil)
        #expect(!String(decoding: bytes, as: UTF8.self).contains(token))
        #expect(String(decoding: bytes, as: UTF8.self).contains(hex(PureSHA256.hash(Data(token.utf8)))))
        // 32 random bytes, base64url without padding.
        #expect(token.count == 43 && token.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" })
        #expect(try d.add(name: "Other") != token)
        try d.touch(name: "Test iPad")
        #expect(try mode(file.path) == 0o600)
        let row = try d.list().first { $0.name == "Test iPad" }
        #expect(row?.lastSeen != nil)
        #expect(try d.list().first { $0.name == "Other" }?.lastSeen == nil)
    }

    @Test("P3 the pure-Swift SHA-256 matches NIST and CryptoKit") func sha256() throws {
        #expect(hex(PureSHA256.hash(Data())) == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        #expect(hex(PureSHA256.hash(Data("abc".utf8))) == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        #expect(hex(PureSHA256.hash(Data("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq".utf8))) == "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1")
        #if canImport(CryptoKit)
        var rng = SystemRandomNumberGenerator()
        for i in 0..<100 {
            let length = i < 70 ? i : Int.random(in: 70...300, using: &rng)
            let input = Data((0..<length).map { _ in UInt8.random(in: 0...255, using: &rng) })
            #expect(PureSHA256.hash(input) == Array(SHA256.hash(data: input)), "length \(length)")
        }
        #endif
    }

    @Test("P4 the socket routes add, list and remove a device, and never list a token") func socketRoutes() throws {
        let folder = try tempFolder()
        let path = folder.appendingPathComponent("agent.sock").path
        let devices = Devices(folder: folder)
        let server = try AgentServer(socket: path, router: Router(store: try Store(path: ":memory:"), dispatcher: { nil }, devices: devices))
        defer { server.close() }
        let thread = Thread { for _ in 0..<4 { server.serveOne(waitingAtMost: 10_000) } }
        thread.start()
        func json(_ method: String, _ target: String, _ body: String = "") throws -> (Int, Any?) {
            let text = try rawRequest(path, "\(method) \(target) HTTP/1.1\r\nHost: x\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)")
            let status = Int(text.split(separator: " ").dropFirst().first ?? "") ?? 0
            let payload = text.range(of: "\r\n\r\n").map { Data(text[$0.upperBound...].utf8) } ?? Data()
            return (status, try? JSONSerialization.jsonObject(with: payload))
        }
        let (made, added) = try json("POST", "/agent/devices", #"{"name":"Test iPad"}"#)
        let token = try #require((added as? [String: Any])?["token"] as? String)
        #expect(made == 200 && token.count == 43)
        #expect(try devices.device(forToken: token)?.name == "Test iPad")
        let (listed, rows) = try json("GET", "/agent/devices")
        let list = try #require(rows as? [[String: Any]])
        #expect(listed == 200 && list.map { $0["name"] as? String } == ["Test iPad"])
        #expect(list.allSatisfy { $0["token"] == nil && $0["tokenHash"] == nil && $0["created"] != nil })
        let (removed, _) = try json("POST", "/agent/devices/remove", #"{"name":"Test iPad"}"#)
        #expect(removed == 200)
        #expect(try devices.device(forToken: token) == nil)
        let (missing, _) = try json("POST", "/agent/devices/remove", #"{"name":"Test iPad"}"#)
        #expect(missing == 403)
    }
}

private func rawRequest(_ path: String, _ text: String) throws -> String {
    #if canImport(Glibc)
    let fd = socket(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0)
    #else
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    #endif
    guard fd >= 0 else { throw POSIXError(.EIO) }
    defer { _ = close(fd) }
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    withUnsafeMutableBytes(of: &addr.sun_path) { buf in for (i, b) in path.utf8.prefix(buf.count - 1).enumerated() { buf[i] = b } }
    let ok = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
    guard ok == 0 else { throw POSIXError(.ECONNREFUSED) }
    let bytes = Array(text.utf8)
    _ = bytes.withUnsafeBytes { send(fd, $0.baseAddress, $0.count, 0) }
    var out = Data(), chunk = [UInt8](repeating: 0, count: 4096)
    while true { let n = recv(fd, &chunk, chunk.count, 0); if n <= 0 { break }; out.append(contentsOf: chunk[0..<n]) }
    return String(decoding: out, as: UTF8.self)
}
