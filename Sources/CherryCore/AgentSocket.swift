import Foundation
#if canImport(Glibc)
import Glibc
private let stream = Int32(SOCK_STREAM.rawValue)
private func closeSocket(_ fd: Int32) { _ = Glibc.close(fd) }
#elseif canImport(Darwin)
import Darwin
private let stream = SOCK_STREAM
private func closeSocket(_ fd: Int32) { _ = Darwin.close(fd) }
#endif

/// One HTTP request on CherryAgent's Unix socket. Nil when nothing answers there. Blocking: call it off the main thread.
public func agentHTTP(socket path: String, method: String, target: String, headers: [String: String] = [:], body: Data? = nil, timeout: Int = 30) -> (status: Int, data: Data)? {
    let fd = socket(AF_UNIX, stream, 0)
    guard fd >= 0 else { return nil }
    defer { closeSocket(fd) }
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    guard path.utf8.count < MemoryLayout.size(ofValue: addr.sun_path) else { return nil }
    withUnsafeMutableBytes(of: &addr.sun_path) { buf in for (i, b) in path.utf8.enumerated() { buf[i] = b } }
    let connected = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
    guard connected == 0 else { return nil }
    var limit = timeval(tv_sec: timeout, tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
    #if canImport(Darwin)
    var one: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    #endif
    var head = "\(method) \(target) HTTP/1.1\r\nHost: cherry-agent\r\nConnection: close\r\n"
    for (k, v) in headers.sorted(by: { $0.key < $1.key }) where !v.contains("\r") && !v.contains("\n") { head += "\(k): \(v)\r\n" }
    if let body { head += "Content-Length: \(body.count)\r\n" }
    let request = Data((head + "\r\n").utf8) + (body ?? Data())
    let sent = request.withUnsafeBytes { buf -> Bool in
        var done = 0
        while done < buf.count { let n = send(fd, buf.baseAddress! + done, buf.count - done, 0); if n <= 0 { return false }; done += n }
        return true
    }
    guard sent else { return nil }
    var reply = Data(), chunk = [UInt8](repeating: 0, count: 65_536)
    while true { let n = recv(fd, &chunk, chunk.count, 0); if n <= 0 { break }; reply.append(contentsOf: chunk[0..<n]) }
    guard let end = reply.range(of: Data("\r\n\r\n".utf8)) else { return nil }
    let statusLine = String(decoding: reply[..<end.lowerBound], as: UTF8.self).split(separator: "\r\n").first ?? ""
    guard let status = statusLine.split(separator: " ").dropFirst().first.flatMap({ Int($0) }) else { return nil }
    return (status, Data(reply[end.upperBound...]))
}
