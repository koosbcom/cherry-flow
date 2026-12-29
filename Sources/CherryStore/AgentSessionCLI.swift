import Foundation

let agentSessionUsage = """
cherry-flow agent new --prompt-file FILE --cwd DIR --provider NAME [--model NAME] [--effort LEVEL]
                      [--card ID] [--role ROLE] [--title TITLE] [--access full|readOnly] [--project PROJECT]
cherry-flow agent send --thread ID --prompt-file FILE [--cwd DIR] [--delivery ID]
cherry-flow agent status|read|pending|stop|settle|model --thread ID
cherry-flow agent answer --thread ID --request REQUEST_ID (--prompt-file FILE | --text TEXT)
cherry-flow agent switch --thread ID --provider NAME [--model NAME] [--effort LEVEL]
cherry-flow agent limits
"""

private enum SessionAction: String {
    case new, send, status, read, pending, answer, stop, settle, model, `switch`, limits

    var options: Set<String> {
        switch self {
        case .new: ["cwd", "prompt-file", "provider", "model", "effort", "card", "role", "title", "access", "project"]
        case .send: ["thread", "prompt-file", "cwd", "delivery"]
        case .answer: ["thread", "request", "request-id", "prompt-file", "text"]
        case .switch: ["thread", "provider", "model", "effort"]
        case .limits: []
        default: ["thread"]
        }
    }
}

private func sessionOptions(_ args: ArraySlice<String>, allowed: Set<String>) -> [String: String]? {
    var options: [String: String] = [:]
    var tokens = args.makeIterator()
    while let option = tokens.next() {
        guard option.hasPrefix("--"), option.count > 2 else { return nil }
        let parts = option.dropFirst(2).split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
        let name = String(parts[0])
        guard allowed.contains(name), options[name] == nil else { return nil }
        let value = parts.count == 2 ? String(parts[1]) : tokens.next()
        guard let value, !value.isEmpty, parts.count == 2 || !value.hasPrefix("--") else { return nil }
        options[name] = value
    }
    return options
}

public func runAgentSessionCommand(
    _ args: [String], call: AgentCall, readFile: (String) -> String?
) -> (code: Int32, output: String) {
    func failure(_ code: Int32, _ message: String) -> (Int32, String) {
        (code, String(decoding: Router.failure(400, message).body, as: UTF8.self))
    }

    let help = ["--help", "-h", "help"]
    if args.count == 2, help.contains(args[1]) { return (0, agentSessionUsage) }
    guard args.count >= 2, let action = SessionAction(rawValue: args[1]) else {
        return failure(2, "Unknown agent command. See cherry-flow agent --help.")
    }
    if args.count == 3, help.contains(args[2]) { return (0, agentSessionUsage) }
    guard let options = sessionOptions(args.dropFirst(2), allowed: action.options) else {
        return failure(2, "Invalid agent options. See cherry-flow agent --help.")
    }

    let thread = options["thread"]
    if action.options.contains("thread"), thread == nil { return failure(2, "Missing --thread.") }
    if let thread, !thread.hasPrefix("cf-") { return failure(1, nonNativeSessionMessage) }
    let segment = thread?.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
    let sessions = "/agent/sessions"
    let session = "\(sessions)/\(segment)"
    var body: [String: String] = [:]
    if let file = options["prompt-file"] {
        guard let text = readFile(file) else { return failure(2, "Could not read the prompt file.") }
        body["text"] = text
    }

    let method: String, target: String
    switch action {
    case .new:
        guard let cwd = options["cwd"], let provider = options["provider"], let prompt = body.removeValue(forKey: "text") else {
            return failure(2, "Agent new needs --cwd, --provider and --prompt-file.")
        }
        let directory = URL(fileURLWithPath: cwd, isDirectory: true).standardizedFileURL.path
        body = ["cwd": directory, "provider": provider, "prompt": prompt]
        for key in ["model", "effort", "card", "role", "title", "access"] { body[key] = options[key] }
        (method, target) = ("POST", sessions)
    case .send:
        guard body["text"] != nil else { return failure(2, "Agent send needs --prompt-file.") }
        if let cwd = options["cwd"] {
            body["cwd"] = URL(fileURLWithPath: cwd, isDirectory: true).standardizedFileURL.path
        }
        // A message sent again with the same delivery ID is not delivered twice (the Operator's answer, CF-645).
        body["delivery"] = options["delivery"]
        (method, target) = ("POST", session + "/send")
    case .status: (method, target) = ("GET", session)
    case .read: (method, target) = ("GET", session + "/last?assistant=1")
    case .pending: (method, target) = ("GET", session + "/pending")
    case .answer:
        guard let request = options["request"] ?? options["request-id"],
              options["request"] == nil || options["request-id"] == nil,
              options["text"] == nil || body["text"] == nil,
              let text = options["text"] ?? body["text"] else {
            return failure(2, "Agent answer needs --request and either --text or --prompt-file.")
        }
        body = ["requestId": request, "text": text]
        (method, target) = ("POST", session + "/answer")
    case .stop, .settle:
        (method, target) = ("POST", session + "/" + action.rawValue)
    case .model: (method, target) = ("GET", session + "?model=1")
    case .switch:
        guard let provider = options["provider"] else { return failure(2, "Agent switch needs --provider.") }
        body = ["provider": provider]
        body["model"] = options["model"]
        body["effort"] = options["effort"]
        (method, target) = ("POST", session + "/switch")
    case .limits: (method, target) = ("GET", "/agent/limits")
    }

    let payload = body.isEmpty ? nil : try? JSONEncoder().encode(body)
    guard let reply = call(method, target, payload) else { return failure(1, "CherryAgent did not answer.") }
    if (200..<300).contains(reply.status) {
        return (0, String(decoding: reply.data, as: UTF8.self))
    }
    guard let error = try? JSONDecoder().decode(SessionCLIError.self, from: reply.data) else {
        return failure(1, "CherryAgent returned an invalid error response.")
    }
    return failure(1, error.error)
}

private struct SessionCLIError: Decodable {
    let error: String
}
