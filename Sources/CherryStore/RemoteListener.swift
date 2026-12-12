import Foundation

/// The rules for CherryAgent's loopback listener, the one `tailscale serve` puts in front (CF-206).
/// Every request needs a paired device's token, only an allow-list of routes is open, and every write is the user's.
public enum RemoteListener {
    /// Nil without a valid `Authorization: Bearer` token. Otherwise the request as the router should see it:
    /// whatever author or device the client claimed is replaced by `user` and the token's device name.
    public static func authorize(_ request: HTTPRequest, devices: Devices) -> HTTPRequest? {
        // Header names ignore case; one spelling each, so no "X-Cherry-Author" slips past the replacement below.
        var r = request
        r.headers = Dictionary(request.headers.map { ($0.key.lowercased(), $0.value) }, uniquingKeysWith: { first, _ in first })
        guard let token = bearer(r.headers["authorization"]), let device = (try? devices.device(forToken: token)) ?? nil else { return nil }
        r.headers["authorization"] = nil // no route needs it, so nothing can log it
        r.headers["x-cherry-author"] = "user"
        r.headers["x-cherry-device"] = device.name
        return r
    }

    /// Whether the route is open on this listener. agent/*, changes and card creation stay on the socket.
    public static func allowed(_ r: HTTPRequest) -> Bool {
        let p = Router.segments(r.path)
        func matches(_ method: String, _ pattern: String) -> Bool {
            let parts = pattern.split(separator: "/").map(String.init)
            return r.method == method && parts.count == p.count && zip(parts, p).allSatisfy { $0 == "*" || $0 == $1 }
        }
        if p.count >= 2, p[0] == "remote" { return true } // later cards' iPad routes
        if matches("GET", "health") || matches("GET", "1/boards/*/lists") || matches("GET", "1/cards/*") || matches("GET", "1/cards/*/actions") { return true }
        if matches("POST", "1/cards/*/actions/comments") { return true }
        if matches("PUT", "1/cards/*") {
            // Moves only: a desc, a name or anything else the router might read one day is refused.
            let isForm = r.isForm
            guard isForm || r.body.isEmpty else { return false }
            var fields = Set(r.query.keys)
            if isForm { fields.formUnion(formDecode(String(decoding: r.body, as: UTF8.self)).keys) }
            return fields.isSubset(of: ["idList", "pos"])
        }
        return false
    }

    /// The reply to one request from the listener, and the device to log it under ("-" when there is none).
    static func respond(_ request: HTTPRequest, router: Router, devices: Devices) -> (HTTPResponse, String) {
        guard let r = authorize(request, devices: devices) else {
            return (Router.failure(401, "Send Authorization: Bearer with the token of a paired device."), "-")
        }
        let device = r.headers["x-cherry-device"] ?? "-"
        guard allowed(r) else { return (Router.failure(403, "\(r.method) \(r.path) is not open to paired devices."), device) }
        return (router.handle(r), device)
    }

    private static func bearer(_ header: String?) -> String? {
        guard let header, let space = header.firstIndex(of: " "), header[..<space].lowercased() == "bearer" else { return nil }
        let token = header[space...].trimmingCharacters(in: .whitespaces)
        return token.isEmpty ? nil : token
    }
}
