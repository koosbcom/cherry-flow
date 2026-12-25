import Foundation
#if canImport(Network)
import Network
#endif
import Synchronization

/// A failure outside the app's control during onboarding. Each one has a plain sentence that says what happened and
/// what to do, always ending in Try again, with no technical words. Cases carry no provider: the UI shows the message
/// under the provider's own button.
public enum OnboardingProblem: String, Equatable, Sendable, CaseIterable {
    case offline
    case loginCancelled
    case loginTimedOut
    case loginFailed
    case serviceBusy
    case downloadDamaged
    case noSpace
    case appleToolsNotInstalled
    case installFailed
    case configNotSaved

    /// The sentence shown to the person, in the app's language.
    public var message: String {
        switch self {
        case .offline:
            coreText("No internet connection. Check your Wi‑Fi and click Try again.", table: "Onboarding")
        case .loginCancelled:
            coreText("Sign-in was cancelled. Click Try again when you want to sign in.", table: "Onboarding")
        case .loginTimedOut:
            coreText("Sign-in took too long. Click Try again and finish signing in in the window.", table: "Onboarding")
        case .loginFailed:
            coreText("Sign-in did not finish. Click Try again and sign in with your account.", table: "Onboarding")
        case .serviceBusy:
            coreText("The service did not respond right now. Wait a minute and click Try again.", table: "Onboarding")
        case .downloadDamaged:
            coreText("The download came out damaged. Click Try again to download it once more.", table: "Onboarding")
        case .noSpace:
            coreText("Your Mac is out of space. Free up space and click Try again.", table: "Onboarding")
        case .appleToolsNotInstalled:
            coreText("The Apple tools installation did not finish. Click Try again, then Install in the Apple window.", table: "Onboarding")
        case .installFailed:
            coreText("The installation did not finish. Click Try again.", table: "Onboarding")
        case .configNotSaved:
            coreText("The settings could not be saved. Click Try again.", table: "Onboarding")
        }
    }

    /// The fixed English line for the error log. It names only the outcome, never command output, which can hold an account or a token.
    public var logLine: String { "onboarding problem: \(rawValue)" }

    /// Classifies a `URLError` code (`NSURLError…`). Nil when the code is not one of these problems.
    public static func problem(urlErrorCode code: Int) -> OnboardingProblem? {
        switch code {
        // Not connected, connection lost, host not found, cannot connect, DNS failed, roaming off, data not allowed.
        case -1009, -1005, -1003, -1004, -1006, -1018, -1020: .offline
        // Timed out, bad server response.
        case -1001, -1011: .serviceBusy
        // User cancelled authentication.
        case -1012: .loginCancelled
        // Cannot decode raw or content data, cannot parse response, download decoding failed.
        case -1015, -1016, -1017, -3006, -3007: .downloadDamaged
        default: nil
        }
    }

    /// Classifies a `curl` exit status. Nil for success and for statuses that are not one of these problems.
    public static func problem(curlExit status: Int32) -> OnboardingProblem? {
        switch status {
        // Could not resolve host, could not connect, timed out. A receive failure (56) is left out: the server can cut a transfer while the Mac is online.
        case 6, 7, 28: .offline
        // The server answered with an HTTP error.
        case 22: .serviceBusy
        // Could not write the downloaded data to disk.
        case 23: .noSpace
        // Partial file.
        case 18: .downloadDamaged
        default: nil
        }
    }

    /// Classifies an `errno` from a file or network call. Nil when it is not one of these problems.
    public static func problem(posixErrno code: Int32) -> OnboardingProblem? {
        switch code {
        case ENOSPC, EDQUOT: .noSpace
        case ENETDOWN, ENETUNREACH, EHOSTUNREACH: .offline
        default: nil
        }
    }

    /// Classifies an HTTP status: refused, rate limited or a server error means the service is busy.
    public static func problem(httpStatus status: Int) -> OnboardingProblem? {
        switch status {
        case 403, 429, 500...599: .serviceBusy
        default: nil
        }
    }

    /// `.offline` when the probe says the Mac has no connection, nil otherwise.
    public static func problem(connectivity probe: some ConnectivityProbe) async -> OnboardingProblem? {
        await probe.isOnline() ? nil : .offline
    }
}

/// Words a person without technical background should never see in an onboarding message.
public let onboardingTechnicalWords = [
    "Terminal", "CLI", "npm", "Homebrew", "brew", "gh", "git", "API", "token", "PATH", "OAuth", "localhost", "stderr", "exit", "código de saída",
]

/// The technical words in `text`, in the order of `onboardingTechnicalWords`, each once. Matches whole words, ignoring case,
/// so other cards can check their own texts. Accents match whether they are written precomposed or decomposed.
public func technicalWords(in text: String) -> [String] {
    // Both sides go to the same precomposed form, so "ó" typed as "o" plus a combining accent still matches.
    let text = text.precomposedStringWithCanonicalMapping
    return onboardingTechnicalWords.filter { word in
        let word = word.precomposedStringWithCanonicalMapping
        let pattern = #"(?<![\p{L}\p{N}])"# + NSRegularExpression.escapedPattern(for: word) + #"(?![\p{L}\p{N}])"#
        return text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }
}

/// Tells whether the Mac has an internet connection. Tests pass a fake.
public protocol ConnectivityProbe: Sendable {
    func isOnline() async -> Bool
}

#if canImport(Network)
/// Reads the current network path once with `NWPathMonitor`.
public struct NetworkConnectivityProbe: ConnectivityProbe {
    public init() {}

    public func isOnline() async -> Bool {
        let monitor = NWPathMonitor()
        let answered = Mutex(false)
        let online = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            // The handler runs again on every change; only the first answer counts.
            monitor.pathUpdateHandler = { path in
                let first = answered.withLock { done in
                    defer { done = true }
                    return !done
                }
                if first { continuation.resume(returning: path.status == .satisfied) }
            }
            monitor.start(queue: DispatchQueue(label: "cherry.connectivity-probe"))
        }
        monitor.cancel()
        return online
    }
}
#endif
