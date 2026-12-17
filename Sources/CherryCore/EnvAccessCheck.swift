import Foundation

// CF-372: the real AccessCheck port, as the Node dispatcher's envCheck. It asks only whether access exists:
// `security find-generic-password` without -w or -g prints no secret, and only its exit code is read.

public struct EnvAccessCheck: AccessCheck {
    /// Full paths, nil when the tool is not installed: the check then answers false and the card waits in Needs you.
    public let aws: String?
    public let security: String?
    public let runner: CommandRunner
    public let dir: URL

    public init(aws: String?, security: String? = "/usr/bin/security", runner: CommandRunner, dir: URL = FileManager.default.temporaryDirectory) {
        self.aws = aws; self.security = security; self.runner = runner; self.dir = dir
    }

    public func has(_ need: AccessNeed) async -> Bool {
        switch need {
        case .aws(let profile):
            guard let aws else { return false }
            let result = runner.run([aws, "configure", "list-profiles"], in: dir)
            guard result.status == 0 else { return false }
            return result.out.split(whereSeparator: \.isNewline).contains { $0.trimmingCharacters(in: .whitespaces) == profile }
        case .keychain(let service, let account):
            guard let security else { return false }
            var args = [security, "find-generic-password", "-s", service]
            if let account { args += ["-a", account] }
            return runner.run(args, in: dir).status == 0
        }
    }
}
