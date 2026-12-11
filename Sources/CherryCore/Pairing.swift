import Foundation

/// The one string the Mac app shows and the iPad reads: the agent's https address and the iPad's token.
/// `cherryflow-pair:v1:` then base64url of `{"url": …, "token": …}`.
public enum Pairing {
    public static let prefix = "cherryflow-pair:v1:"

    private struct Payload: Codable { var url: String; var token: String }

    public static func encode(url: URL, token: String) -> String {
        let data = (try? JSONEncoder().encode(Payload(url: url.absoluteString, token: token))) ?? Data()
        return prefix + base64URL(data)
    }

    /// Nil for anything but a v1 string with an https address that names a host and a non-empty token.
    public static func decode(_ text: String) -> (url: URL, token: String)? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.hasPrefix(prefix), let data = base64URLDecode(String(text.dropFirst(prefix.count))),
              let p = try? JSONDecoder().decode(Payload.self, from: data),
              let url = URL(string: p.url), url.scheme?.lowercased() == "https", let host = url.host, !host.isEmpty,
              !p.token.isEmpty else { return nil }
        return (url, p.token)
    }
}

/// Base64 with `-` and `_` for `+` and `/`, and no `=` padding, so it fits in a URL or a pasted line.
public func base64URL(_ data: Data) -> String {
    data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
}

public func base64URLDecode(_ text: String) -> Data? {
    guard text.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }) else { return nil }
    var s = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
    if s.count % 4 != 0 { s += String(repeating: "=", count: 4 - s.count % 4) }
    return Data(base64Encoded: s)
}
